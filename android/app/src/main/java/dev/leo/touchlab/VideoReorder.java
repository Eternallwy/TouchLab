package dev.leo.touchlab;

import java.util.ArrayList;
import java.util.function.BooleanSupplier;
import static dev.leo.touchlab.VideoWire.*;

/** Small reorder window. A complete IDR always bypasses any old gaps. Single IO thread. */
final class VideoReorder {
    private static final int WINDOW = 8, P_WAIT_MS = 40, IDR_WAIT_MS = 140;
    // A paced packet train can outlast the normal reorder window. Give a
    // progressing frame a bounded tail, independent of the key request timer.
    private static final int GAP_MS = 20, P_LIMIT_MS = 72, IDR_LIMIT_MS = 160;
    // A TL4 relay delivers bursts in order. Only an otherwise empty queue
    // may wait out a burst pause. Neither a status packet nor a duplicate
    // counts as progress, and the age limit is absolute.
    private static final int RELAY_P_IDLE_MS = 220, RELAY_P_LIMIT_MS = 320;
    private static final int RELAY_IDR_IDLE_MS = 320, RELAY_IDR_LIMIT_MS = 750;
    private static final int LARGE_IDR_IDLE_MS = 400, LARGE_IDR_LIMIT_MS = 1100;
    private static final int REQUEST_MS = 20, RETRY_MS = 100, TAIL_MS = 30, REPAIR_LIMIT_MS = 950;
    // Mirror VideoPacer.relayRate and VideoSender's absolute first-send cutoff.
    private static final int IDR_TRAIN_MS = 700, IDR_SEND_LIMIT_MS = 860;
    // One round trip on the hotspot can exceed 60 ms. Only a successfully
    // requested repair buys this extra wait, still within eight frames.
    private static final int P_REORDER_MS = 4, P_REPAIR_MS = 90, P_REPAIR_LIMIT_MS = 110;
    private static final int P_CACHE_PARTS = 32, P_MAX_REPAIR = 8;
    // A brief radio pause may stall *all* packets halfway through a picture.
    // Preserve this reference a little longer only while nothing queues behind it.
    private static final int SOLO_P_LIMIT_MS = 120, UDP_TAIL_MS = 8;
    private final ArrayList<Frame> frames = new ArrayList<>(WINDOW);
    private final VideoClient.Listener listener;
    private final boolean relay443;
    private final BooleanSupplier fast;
    private final Timing timing = new Timing();
    private int epoch, retired, width, height;
    int lastCompleted, lastKeyFrame;
    volatile int lost, recovered, delivered;
    volatile int relaySavedP, relaySavedIdr;
    private volatile int missingBefore, expiredP, expiredIdr, overflow, lateComplete, soloComplete;
    private volatile int repairRequests, requestedParts;
    private volatile int predictionRequests, wholeRequests, completedAfterRequest;
    private volatile int dependencyDrops, repairTimeouts, multiGroupRequests;
    private int pendingPrediction;
    private long predictionUntil;
    private long nextRepair = Long.MIN_VALUE;
    boolean needKey = true;

    VideoReorder(VideoClient.Listener listener) { this(listener,false); }

    VideoReorder(VideoClient.Listener listener,boolean relay443) {
        this(listener,relay443,()->false);
    }

    VideoReorder(VideoClient.Listener listener,boolean relay443,BooleanSupplier fast) {
        this.listener=listener;
        this.relay443=relay443;
        this.fast=fast;
    }

    // Use the datagram loss deadlines on UDP. The longer grace period
    // only makes sense when an ordered stream can still deliver the tail.
    private boolean orderedRelay() { return relay443 && !fast.getAsBoolean(); }

    boolean stationaryAt(int epoch, int number) {
        return this.epoch == epoch && !needKey && lastCompleted == number && frames.isEmpty();
    }

    String reorderReport() {
        return "\n组帧超时 · 缺前序 "+missingBefore+" 次，预测帧 "+expiredP+" 次，关键帧 "+expiredIdr
                +" 次。窗口挤出 "+overflow+" 次，宽限补齐 "+lateComplete+" 帧，其中单帧延长补齐 "
                +soloComplete+" 帧。\n关键帧补片请求 "+repairRequests+" 次，共 "+requestedParts+" 片。"
                +"\n预测帧补片请求 "+predictionRequests+" 次，其中整帧 "+wholeRequests+" 次，请求后补齐 "
                +completedAfterRequest+" 帧。"
                +"\n预测帧恢复 · 依赖失效 "+dependencyDrops+" 帧，补片超时 "+repairTimeouts
                +" 次，跨组补片 "+multiGroupRequests+" 次。"
                +timing.report(relay443);
    }

    static final class Missing {
        final int epoch, frame, base;
        final long mask;
        Missing(int epoch, int frame, int base, long mask) {
            this.epoch = epoch;
            this.frame = frame;
            this.base = base;
            this.mask = mask;
        }
    }

    // Only a successor proves there is a gap. Never speculate when a desktop
    // is idle or when waiting for a new reference. The sender caches at most
    // eight predictions, so give only the first hole one round trip.
    long predictionDue(long now) {
        if (!relay443 || needKey || pendingPrediction!=0 || frames.isEmpty() || !fast.getAsBoolean())
            return Long.MAX_VALUE;
        Frame head = frames.get(0);
        boolean partial = head.number==retired+1;
        if (partial && (frames.size()<2 || head.predictionMask()==0)) return Long.MAX_VALUE;
        long evidence = frames.get(partial ? 1 : 0).start;
        for (int i=0;i<frames.size();i++) {
            Frame f = frames.get(i);
            if (f.key || f.width!=width || f.height!=height || f.number-retired>WINDOW
                    || now-f.start>=(partial && f==head ? P_LIMIT_MS : P_WAIT_MS))
                return Long.MAX_VALUE;
            if (f.number>retired+1) evidence = Math.min(evidence,f.start);
        }
        return Math.max(nextRepair,evidence+P_REORDER_MS);
    }

    Missing missing(long now) {
        if (!relay443 || now<nextRepair) return null;
        if (now>=predictionDue(now)) {
            Frame head = frames.get(0);
            long mask = head.number==retired+1 ? head.predictionMask() : 0xff;
            return new Missing(epoch,retired+1,0,mask);
        }
        // Only the newest incomplete IDR can still be in the sender's cache.
        // The same assembly and retry limits apply across UDP/TCP handoffs.
        for (int i=frames.size()-1;i>=0;i--) {
            Frame f = frames.get(i);
            if (!f.key) continue;
            if (!f.largeKey() || relayExpired(f,now)) return null;
            return f.missing(epoch,now);
        }
        return null;
    }

    void requested(Missing request, long now) {
        if (request.epoch!=epoch || frames.isEmpty() || request.frame<=retired) return;
        Frame head = frames.get(0);
        if (!head.key && request.frame==retired+1) {
            pendingPrediction = request.frame;
            predictionUntil = now+P_REPAIR_MS;
            for (Frame f : frames) predictionUntil = Math.min(predictionUntil,f.start+P_REPAIR_LIMIT_MS);
            nextRepair = now+REQUEST_MS;
            predictionRequests++;
            if (head.number>request.frame) wholeRequests++;
            else if (head.present.length>GROUP) multiGroupRequests++;
            return;
        }
        for (Frame f : frames) {
            if (f.number!=request.frame) continue;
            if (f.retryAt==null) f.retryAt = new long[f.present.length];
            for (long bits=request.mask;bits!=0;bits&=bits-1) {
                int index = request.base+Long.numberOfTrailingZeros(bits);
                f.retryAt[index] = f.retryAt[index]==0 ? now+RETRY_MS : Long.MAX_VALUE;
            }
            f.requested += Long.bitCount(request.mask);
            f.nextBase = request.base+64 < f.present.length ? request.base+64 : 0;
            nextRepair = now+REQUEST_MS;
            repairRequests++;
            requestedParts += Long.bitCount(request.mask);
            return;
        }
    }

    // A request need not destroy a usable reference. If a delayed packet or
    // parity fills the gap first, drain in order without waiting for the IDR.
    boolean wantsKey(long now) {
        if (frames.isEmpty()) return needKey;
        if (pendingPrediction!=0) return now>=predictionUntil;
        if (predictionDue(now)!=Long.MAX_VALUE) return false;
        // The local path can afford a speculative request after 40 ms. A
        // relay IDR can itself fill a whole send window. Wait for a real
        // loss while this reference can still complete, including by XOR.
        if (soloRelay(frames.get(0))) return relayExpired(frames.get(0),now);
        for (int i=frames.size()-1;i>=0;i--) {
            Frame f = frames.get(i);
            if (relay443 && f.largeKey()) return relayExpired(f,now);
            if (f.key) return !orderedRelay() && now-f.progress >= P_WAIT_MS;
        }
        if (needKey) return true;
        if (orderedRelay()) return false; // expire() runs before each request decision.
        Frame head = frames.get(0);
        if (head.number > retired+1) return now-head.start >= GAP_MS;
        if (frames.size() == 1) {
            // On fast TL4, a short radio pause often ends with the original
            // tail. A speculative IDR also resets the sender's rate recovery.
            int quiet = relay443 && head.width==width && head.height==height ? P_LIMIT_MS : P_WAIT_MS;
            return now-head.progress >= quiet;
        }
        return now-Math.max(head.progress,frames.get(1).start) >= GAP_MS;
    }

    void reset(int epoch) {
        timing.resetAnchor();
        pendingPrediction = 0;
        nextRepair = Long.MIN_VALUE;
        lastKeyFrame = 0;
        if (epoch != this.epoch) {
            this.epoch = epoch;
            retired = lastCompleted = 0;
        } else if (!frames.isEmpty()) {
            retired = frames.get(frames.size()-1).number;
        }
        frames.clear();
        needKey = true;
    }

    void receive(Packet p, long now) {
        if (p.epoch != epoch || p.frame <= retired || p.status()) return;
        // Keep a whole-frame repair alive through expiry. Clearing it here
        // would let a 40 ms old successor retire an in-time IDR as a gap.
        expire(now,p);
        if (p.frame <= retired) return;
        // A missing number could still be a reordered IDR. Only skip the
        // immediate successor when the reference is already irrecoverable.
        if (needKey && !p.key() && p.frame==retired+1
                && (frames.isEmpty() || frames.get(0).number>p.frame)) {
            dependencyDrops++;
            discardThrough(p.frame);
            drain(now);
            return;
        }
        int at = 0;
        while (at < frames.size() && frames.get(at).number < p.frame) at++;
        if (at == frames.size() || frames.get(at).number != p.frame) {
            if (frames.size() == WINDOW) {
                // Keep the bounded queue even on a burst of out-of-order datagrams.
                if (at == 0) {
                    if (!p.key()) return;
                    frames.remove(WINDOW-1);
                } else {
                    discardThrough(frames.get(0).number);
                    at--;
                }
                overflow++;
            }
            frames.add(at,new Frame(p,now));
        }
        Frame frame = frames.get(at);
        // Once the missing predecessor is known to be an IDR, its own
        // assembly deadline takes over from the prediction repair timer.
        if (frame.key && frame.number==pendingPrediction) pendingPrediction = 0;
        if (frame.put(p,now) && frame.key && frame.number > retired+1) {
            discardThrough(frame.number-1);
        }
        drain(now);
    }

    void expire(long now) { expire(now,null); }

    private boolean soloRelay(Frame f) {
        return orderedRelay() && frames.size()==1 && (f.key || (!needKey && f.number==retired+1
                && f.width==width && f.height==height));
    }

    private static boolean relayExpired(Frame f, long now) {
        if (f.largeKey()) return now-f.start>=LARGE_IDR_LIMIT_MS || now-f.progress>=LARGE_IDR_IDLE_MS;
        return now-f.start >= (f.key ? RELAY_IDR_LIMIT_MS : RELAY_P_LIMIT_MS)
                || now-f.progress >= (f.key ? RELAY_IDR_IDLE_MS : RELAY_P_IDLE_MS);
    }

    // During solitary grace a resumed UDP burst can start with the next
    // picture, just ahead of the missing tail. Keep only that one successor.
    // Its first arrival fixes the grace period, even across duplicate packets.
    private boolean reorderedTail(Frame head, Packet arriving, long now) {
        if (!relay443 || !fast.getAsBoolean() || needKey || head.key || head.number!=retired+1
                || head.width!=width || head.height!=height || frames.size()>2
                || now-head.start>=SOLO_P_LIMIT_MS || !head.repairableTail()) return false;
        if (frames.size()==1)
            return arriving!=null && !arriving.key() && arriving.frame==head.number+1
                    && arriving.width==width && arriving.height==height;
        Frame next = frames.get(1);
        return next.number==head.number+1 && !next.key && next.width==width && next.height==height
                && next.start-head.start>=P_LIMIT_MS && now-next.start<UDP_TAIL_MS
                && (arriving==null || arriving.frame<=next.number);
    }

    private void expire(long now, Packet arriving) {
        while (!frames.isEmpty()) {
            Frame head = frames.get(0);
            if (pendingPrediction!=0) {
                if (now<predictionUntil) return;
                repairTimeouts++;
                if (head.number==pendingPrediction) expiredP++; else missingBefore++;
                discardThrough(pendingPrediction);
                drain(now);
                continue;
            }
            long age = now-head.start;
            if (age < head.waitMs()) return;
            // Check the deadline before admitting even the final fragment.
            // An oversized TL4 IDR can outlast the normal reordering deadline
            // even without loss. Keep its independent progress and total limits.
            if ((relay443 && head.largeKey()) || (soloRelay(head) && (arriving==null || arriving.frame==head.number))) {
                if (!relayExpired(head,now)) return;
                if (head.key) expiredIdr++; else expiredP++;
            } else if (!head.key && head.number > retired+1) {
                missingBefore++;
            } else {
                // Local paths still issue a soft request after 40 ms. The
                // very first newer packet restores the normal deadline,
                // even before that packet is inserted in the window.
                if (!head.key && !needKey && frames.size()==1 && (arriving==null || arriving.frame<=head.number)
                        && head.width==width && head.height==height && age<SOLO_P_LIMIT_MS) return;
                if (age>=P_LIMIT_MS && reorderedTail(head,arriving,now)) return;
                // A duplicate must not extend the deadline. The first later
                // frame gives a delayed tail one short reordering opportunity.
                long activity = frames.size() == 1 ? head.progress
                        : Math.max(head.progress,frames.get(1).start);
                // A burst may resume with the missing packet itself. Count it
                // before soft expiry, but never beyond the hard deadline.
                // Independent XOR groups can each be waiting on a repair.
                if (age < (head.key ? IDR_LIMIT_MS : P_LIMIT_MS) &&
                        (now-activity < GAP_MS || (!head.key && frames.size()==1)
                                || (arriving!=null && head.accepts(arriving))
                                || (frames.size()<=3 && head.repairableTail()))) return;
                if (head.key) expiredIdr++; else expiredP++;
            }
            discardThrough(head.number);
            drain(now);
        }
    }

    private void discardThrough(int number) {
        pendingPrediction = 0;
        lost = (int)Math.min(Integer.MAX_VALUE,(long)lost + number-retired);
        retired = number;
        while (!frames.isEmpty() && frames.get(0).number <= retired) frames.remove(0);
        needKey = true;
    }

    private void drain(long now) {
        while (!frames.isEmpty()) {
            Frame f = frames.get(0);
            if (f.number != retired+1) return;
            if (!f.key && needKey) {
                dependencyDrops++;
                discardThrough(f.number);
                continue;
            }
            if (f.remaining != 0) return;
            if (!f.key && (f.width != width || f.height != height)) {
                discardThrough(f.number);
                continue;
            }
            frames.remove(0);
            retired = lastCompleted = f.number;
            if (f.number==pendingPrediction) {
                // A late original or parity can also have filled the gap.
                if (!f.key) completedAfterRequest++;
                pendingPrediction = 0;
            }
            if (f.key) lastKeyFrame = f.number;
            needKey = false;
            width = f.width;
            height = f.height;
            delivered++;
            if (f.progress-f.start >= f.waitMs()) lateComplete++;
            if (!f.key && f.progress-f.start >= P_LIMIT_MS) soloComplete++;
            boolean ordered = orderedRelay();
            if (ordered) {
                if (f.key && f.pausedIdr) relaySavedIdr++;
                if (!f.key && f.progress-f.start >= SOLO_P_LIMIT_MS) relaySavedP++;
            }
            recovered += f.repairs;
            timing.delivered(f,now,relay443 && !ordered);
            listener.onFrame(f.data,f.key,width,height,epoch,f.number,f.stamp);
        }
    }

    // Compare intervals on each clock, never timestamps across devices.
    // The Mac stamp is the start of fragmentation, before socket pacing.
    // A large first-packet interval also includes sender pacing and IO scheduling.
    private static final class Timing {
        private static final int GAP = 50, SPARSE = 250;
        private int previous, stamp;
        private long first, delivered;
        private boolean key;
        private int keys, slowKeys, afterKey, pairs, sparse, jumps;
        private long sentMs;
        private int sender, arrival, assembly, longest;
        private int largeP, largeAssembly, slowLargeP;
        private long longestLargeP;

        void resetAnchor() { previous = 0; }

        synchronized void delivered(Frame f, long now, boolean fastRelay) {
            boolean large = fastRelay && !f.key && f.data.length>24*CHUNK;
            if (large) {
                // Include time spent waiting on an earlier reference after
                // all fragments of this picture have already arrived.
                long elapsed = now-f.start;
                largeP++;
                if (elapsed>=33) slowLargeP++;
                longestLargeP = Math.max(longestLargeP,elapsed);
            }
            if (f.key) {
                keys++;
                if (f.progress-f.start >= 33) slowKeys++;
            }
            if (previous!=0) {
                long gap = now-delivered;
                long sent = (f.stamp-stamp) & 0xffffffffL;
                if (f.number!=previous+1) {
                    if (gap>=GAP) jumps++;
                } else if (sent>=SPARSE) {
                    sparse++;
                } else {
                    pairs++;
                    sentMs += sent;
                    if (key && sent>=33) afterKey++;
                    if (gap>=GAP) {
                        longest = (int)Math.min(Integer.MAX_VALUE,Math.max(longest,gap));
                        if (sent>=GAP) sender++;
                        else if (f.start-first>=GAP) arrival++;
                        else {
                            assembly++;
                            if (large) largeAssembly++;
                        }
                    }
                }
            }
            previous = f.number;
            stamp = f.stamp;
            first = f.start;
            delivered = now;
            key = f.key;
        }

        synchronized String report(boolean relay443) {
            return "\n关键帧 "+keys+" 帧，首片到补齐至少 33 ms 共 "+slowKeys+" 帧，后续起发间隔至少 33 ms 共 "
                    +afterKey+" 次。\n连续帧 "+pairs+" 对，起发间隔合计 "+sentMs+" ms，另有起发相隔至少 "
                    +SPARSE+" ms 共 "+sparse+" 对。\n连续帧交付间隔至少 "+GAP+" ms 共 "+(sender+arrival+assembly)
                    +" 次，起发已达 "+sender+" 次，首片才达 "+arrival+" 次，组帧交付才达 "+assembly
                    +" 次，最长 "+longest+" ms。另有跳号长间隔 "+jumps+" 次。"
                    +(relay443 ? "\n443 组帧 · 大预测帧 "+largeP+" 帧，交付才达 "+GAP+" ms 共 "+largeAssembly
                        +" 次，首片至交付至少 33 ms 共 "+slowLargeP+" 次，最长 "+longestLargeP+" ms。" : "");
        }
    }

    private static final class Frame {
        final int number, width, height, stamp;
        final boolean key;
        final long start;
        long progress;
        boolean pausedIdr;
        final byte[] data;
        final boolean[] present;
        final byte[][] parity;
        int remaining, repairs, frontier, nextBase, requested;
        long[] retryAt;

        Frame(Packet p, long now) {
            number = p.frame;
            stamp = p.timestamp;
            width = p.width;
            height = p.height;
            key = p.key();
            start = progress = now;
            data = new byte[p.size];
            present = new boolean[p.count];
            parity = new byte[(p.count+GROUP-1)/GROUP][];
            remaining = p.count;
        }

        int waitMs() { return key ? IDR_WAIT_MS : P_WAIT_MS; }

        boolean largeKey() { return key && present.length>32; }

        // One bounded request must cover every unresolved group. A received
        // XOR packet can restore one absent fragment in its own group.
        long predictionMask() {
            if (key || present.length>P_CACHE_PARTS) return 0;
            long mask = 0;
            for (int base=0;base<present.length;base+=GROUP) {
                boolean spare = parity[base/GROUP]!=null;
                for (int i=base;i<Math.min(base+GROUP,present.length);i++) {
                    if (present[i]) continue;
                    if (spare) spare=false;
                    else mask |= 1L<<i;
                }
            }
            // 0xff is reserved for an unseen frame of up to eight parts.
            return mask==0xff || Long.bitCount(mask)>P_MAX_REPAIR ? 0 : mask;
        }

        // The highest index can lead its neighbours by two full XOR groups.
        // Bound the unsent suffix from both the settled prefix and the actual
        // holes. Budget for parity in the remaining stripes, including up to
        // two extra lanes. A short pause mid-train is not evidence of loss.
        private boolean tailDue(long now, int settled) {
            long quiet = now-progress;
            if (quiet<TAIL_MS) return false;
            if (frontier==present.length || now-start>=IDR_SEND_LIMIT_MS) return true;
            int unknown = Math.min(remaining,present.length-settled);
            int seen = present.length-unknown;
            long observed = (progress-start)*present.length/Math.max(1,seen);
            long duration = Math.min(IDR_SEND_LIMIT_MS,Math.max(IDR_TRAIN_MS,observed));
            int slots = unknown+(unknown+GROUP-1)/GROUP+2;
            return quiet*(present.length+parity.length)>=duration*slots;
        }

        Missing missing(int epoch, long now) {
            if (now-start<REQUEST_MS || now-start>=REPAIR_LIMIT_MS) return null;
            // Match the sender's per-key budget and two attempts per part.
            int budget = Math.min(16,Math.min(96,present.length/2)-requested);
            if (budget<=0) return null;
            // The sender interleaves up to three XOR groups (0,8,16,1,9,17...)
            // before sending parity. Leave all three for ordinary reordering.
            int settled = Math.max(0,(frontier/GROUP-3)*GROUP);
            boolean tail = tailDue(now,settled);
            int limit = tail ? present.length : settled;
            if (limit<=0) return null;
            int blocks = (limit+63)/64;
            for (int n=0;n<blocks;n++) {
                int base = (nextBase/64+n)%blocks*64;
                int end = Math.min(limit,base+64), count = 0;
                long mask = 0;
                boolean spare = false;
                for (int i=base;i<end && count<budget;i++) {
                    if (i%GROUP==0) spare = parity[i/GROUP]!=null;
                    if (present[i]) continue;
                    // With parity already present, the final missing fragment
                    // is recovered locally as soon as its siblings arrive.
                    if (spare) { spare=false; continue; }
                    // The Mac serializes repairs behind the original train.
                    // A repeat while still receiving it only adds queue load.
                    if (retryAt!=null && retryAt[i]!=0 &&
                            (!tail || retryAt[i]>now || now-progress<RETRY_MS)) continue;
                    mask |= 1L<<(i-base);
                    count++;
                }
                if (mask!=0) return new Missing(epoch,number,base,mask);
            }
            return null;
        }

        boolean repairableTail() {
            if (remaining == 1) return true;
            if (remaining > parity.length) return false;
            int previous = -1;
            for (int i=0;i<present.length;i++) {
                if (present[i]) continue;
                int group = i/GROUP;
                // The sender omits parity for a final singleton.
                if (group == previous || group*GROUP+1 >= present.length) return false;
                previous = group;
            }
            return true;
        }

        boolean accepts(Packet p) {
            if (remaining == 0 || p.frame != number || p.timestamp != stamp
                    || p.key() != key || width != p.width || height != p.height
                    || p.size != data.length || present.length != p.count) return false;
            if (!p.parity()) return !present[p.index];
            if (parity[p.index/GROUP] != null) return false;
            // A delayed parity packet for an intact group adds no information.
            for (int i=p.index;i<Math.min(p.index+GROUP,present.length);i++) {
                if (!present[i]) return true;
            }
            return false;
        }

        boolean put(Packet p, long now) {
            if (!accepts(p)) return false;
            if (key && now-progress>=IDR_WAIT_MS) pausedIdr = true;
            int group = p.index/GROUP;
            if (p.parity()) {
                parity[group] = new byte[CHUNK];
                System.arraycopy(p.bytes,HEADER,parity[group],0,CHUNK);
            } else {
                int offset = p.index*CHUNK;
                System.arraycopy(p.bytes,HEADER,data,offset,Math.min(CHUNK,data.length-offset));
                present[p.index] = true;
                remaining--;
            }
            if (remaining > 0 && parity[group] != null) repair(group);
            frontier = Math.max(frontier,Math.min(present.length,p.index+(p.parity() ? GROUP : 1)));
            progress = now;
            return remaining == 0;
        }

        private void repair(int group) {
            int first = group*GROUP, end = Math.min(first+GROUP,present.length), missing = -1;
            for (int i=first;i<end;i++) {
                if (!present[i]) {
                    if (missing >= 0) return;
                    missing = i;
                }
            }
            if (missing < 0) return;
            byte[] chunk = parity[group];
            for (int i=first;i<end;i++) {
                if (i == missing) continue;
                int offset = i*CHUNK, n = Math.min(CHUNK,data.length-offset);
                for (int j=0;j<n;j++) chunk[j] ^= data[offset+j];
            }
            int offset = missing*CHUNK;
            System.arraycopy(chunk,0,data,offset,Math.min(CHUNK,data.length-offset));
            present[missing] = true;
            remaining--;
            repairs++;
        }
    }
}
