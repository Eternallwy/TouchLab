package dev.leo.touchlab;

import java.util.ArrayDeque;
import java.util.Arrays;

/** One reassembled Annex B access unit. Ownership transfers from the network thread. */
final class AvcFrame {
    final byte[] data;
    final int width, height, number, sentMs;
    final boolean key;
    final long arrivedUs;

    AvcFrame(byte[] data, boolean key, int width, int height) {
        this(data,key,width,height,0);
    }

    AvcFrame(byte[] data, boolean key, int width, int height, int number) {
        this(data,key,width,height,number,System.nanoTime()/1000);
    }

    AvcFrame(byte[] data, boolean key, int width, int height, int number, long arrivedUs) {
        this(data,key,width,height,number,arrivedUs,(int)(arrivedUs/1000));
    }

    AvcFrame(byte[] data, boolean key, int width, int height, int number, long arrivedUs, int sentMs) {
        this.arrivedUs = arrivedUs;
        this.sentMs = sentMs;
        this.data = data;
        this.key = key;
        this.width = width;
        this.height = height;
        this.number = number;
    }

    // Only scan random access frames. The encoder repeats SPS and PPS before each IDR.
    // MediaCodec receives these once through csd-0 / csd-1 with four-byte prefixes.
    static final class Config {
        final byte[] sps, pps;
        final int offset;
        Config(byte[] sps, byte[] pps, int offset) {
            this.sps = sps;
            this.pps = pps;
            this.offset = offset;
        }
        boolean same(Config other) {
            return other != null && Arrays.equals(sps,other.sps) && Arrays.equals(pps,other.pps);
        }
    }

    private int start(int from) {
        for (int i=from;i+2<data.length;i++) {
            if (data[i]!=0 || data[i+1]!=0) continue;
            if (data[i+2]==1 || (data[i+2]==0 && i+3<data.length && data[i+3]==1)) return i;
        }
        return data.length;
    }

    Config config() {
        byte[] sps = null, pps = null;
        int pos = start(0);
        if (!key || pos!=0) return null;
        while (pos+4<data.length) {
            int header = pos+(data[pos+2]==1 ? 3 : 4);
            if (header+1>=data.length || (data[header]&128)!=0) return null;
            int type = data[header]&31;
            if (type==5) return sps==null || pps==null ? null : new Config(sps,pps,pos);
            if (type>=1 && type<=4) return null;
            int end = start(header+1);
            if (type==7 || type==8) {
                if (end-header<2 || end-header>65536) return null;
                byte[] csd = new byte[4+end-header];
                csd[3] = 1;
                System.arraycopy(data,header,csd,4,end-header);
                if (type==7) sps = csd;
                else pps = csd;
            }
            pos = end;
        }
        return null;
    }

    /** Guarded by the receiver's lock. Never evict a reference and feed its dependents. */
    static final class Pending {
        private static final long BURST_US = 12_000, BRIDGE_US = 24_000, RECENT_OUTPUT_US = 32_000;
        private static final int TAIL_BYTES = 32*1024, FAST_BYTES = 96*1024;
        private static final int IDLE_BURST_US = 4_000, IDLE_BYTES = 64*1024, IDLE_LIMIT_US = 120_000;
        private final ArrayDeque<AvcFrame> frames = new ArrayDeque<>();
        private final boolean relay443;
        private boolean needsKey = true, bridgeUsed;
        private long keyUs, outputUs = Long.MIN_VALUE;
        private int drainedThrough;
        int dropped, burstFrames, overflows, relayExtra, peak;
        int bridged, waitOverflows, capacityOverflows;
        int expanded, idleExpanded, overflowBytes, recentOverflows, quietOverflows;
        long overflowSpanUs;

        Pending() { this(false); }
        Pending(boolean relay443) { this.relay443 = relay443; }

        private int burstBytes(AvcFrame incoming) {
            int bytes = incoming.data.length;
            for (AvcFrame f : frames) bytes += f.data.length;
            return bytes;
        }

        private boolean consecutive(AvcFrame incoming,boolean fast) {
            if (!relay443 || frames.size()>=(fast ? 8 : 12) || incoming.number<=0) return false;
            int expected = incoming.number-frames.size();
            if (expected<=0) return false;
            long last = frames.getFirst().arrivedUs;
            for (AvcFrame f : frames) {
                if (f.number!=expected++ || f.width!=incoming.width || f.height!=incoming.height
                        || f.arrivedUs<last || f.arrivedUs>incoming.arrivedUs) return false;
                last = f.arrivedUs;
            }
            return true;
        }

        void reset() {
            needsKey = true;
            drainedThrough = 0;
            outputUs = Long.MIN_VALUE;
            dropped += frames.size();
            frames.clear();
        }

        // Only successful Surface submissions from this chain count. A previous
        // IDR's last output might still have been inside MediaCodec at reset.
        void submitted(long ptsUs, long nowUs) {
            submitted(ptsUs,nowUs,0);
        }

        void submitted(long ptsUs, long nowUs, int drainedFrame) {
            if (!needsKey && ptsUs>=keyUs && ptsUs<=nowUs) {
                outputUs = nowUs;
                drainedThrough = drainedFrame;
                bridgeUsed = false;
            }
        }

        private boolean recentOutput(AvcFrame incoming) {
            return outputUs!=Long.MIN_VALUE && incoming.arrivedUs>=outputUs
                    && incoming.arrivedUs-outputUs<RECENT_OUTPUT_US;
        }

        // A radio gap can leave a healthy decoder idle until one UDP repair
        // releases all eight pictures. Require proof that the exact previous
        // frame drained the codec and a tighter time and byte limit in this case.
        private boolean admitTail(AvcFrame incoming,boolean fast) {
            if (!consecutive(incoming,fast)) return false;
            int bytes = burstBytes(incoming);
            if (bytes<=TAIL_BYTES) return true;
            if (!fast || bytes>FAST_BYTES) return false;
            if (recentOutput(incoming)) expanded++;
            else {
                AvcFrame first = frames.getFirst();
                if (drainedThrough<=0 || first.number!=drainedThrough+1 || outputUs>first.arrivedUs
                        || incoming.arrivedUs-outputUs>=IDLE_LIMIT_US || bytes>IDLE_BYTES
                        || incoming.arrivedUs-first.arrivedUs>=IDLE_BURST_US) return false;
                idleExpanded++;
            }
            return true;
        }

        // A brief UDP pause can leave three pictures in front of a fourth.
        // Spend one recent decoder completion to bridge it, never a fifth
        // picture or a prolonged stall. No consumer wait is introduced.
        private boolean bridge(AvcFrame incoming,boolean fast,long span) {
            if (!fast || frames.size()!=3 || span>=BRIDGE_US || bridgeUsed || !recentOutput(incoming)
                    || !consecutive(incoming,true) || burstBytes(incoming)>FAST_BYTES) return false;
            bridgeUsed = true;
            bridged++;
            return true;
        }

        // True requests a fresh keyframe. A newer IDR always supersedes older queued work.
        boolean offer(AvcFrame frame) { return offer(frame,false); }

        boolean offer(AvcFrame frame,boolean fast) {
            if (frame.key) {
                reset();
                needsKey = false;
                keyUs = frame.arrivedUs;
            } else if (needsKey) {
                dropped++;
                return false;
            } else if (frames.size()>=3) {
                // Wi-Fi and the reorder window can deliver several pictures
                // together. Let the worker catch up without losing the chain,
                // but never wait to fill a batch or expand a stale backlog.
                long span = frame.arrivedUs - frames.getFirst().arrivedUs;
                boolean late = span<0 || span>=BURST_US && !bridge(frame,fast,span);
                if (late || (frames.size()>=6 && !admitTail(frame,fast))) {
                    if (relay443 && fast) {
                        overflowBytes = Math.max(overflowBytes,burstBytes(frame));
                        overflowSpanUs = Math.max(overflowSpanUs,span);
                        if (recentOutput(frame)) recentOverflows++;
                        else quietOverflows++;
                    }
                    if (late) waitOverflows++;
                    else capacityOverflows++;
                    overflows++;
                    reset();
                    dropped++;
                    return true;
                }
                if (frames.size()>=6) relayExtra++;
                burstFrames++;
            }
            frames.addLast(frame);
            peak = Math.max(peak,frames.size());
            return false;
        }

        AvcFrame poll() { return frames.pollFirst(); }
        boolean empty() { return frames.isEmpty(); }
        int size() { return frames.size(); }
    }

    /** Infer motion cadence from the sender, independent of network bursts and
     * panel refresh. Never synthesize extra pictures for a slower source. */
    static final class SourceClock {
        private int lastNumber, lastSent, samples;
        private long elapsedMs, tickUs = RenderClock.TICK_US;

        void reset() {
            lastNumber = samples = 0;
            elapsedMs = 0;
            tickUs = RenderClock.TICK_US;
        }

        long observe(AvcFrame frame) {
            long delta = (frame.sentMs-lastSent)&0xffffffffL;
            if (lastNumber<=0 || frame.number!=lastNumber+1 || delta>50) {
                reset();
            } else {
                elapsedMs += delta;
                // A single 8 ms pair can be a burst of 60 fps frames. Average
                // a short run across the wrapping millisecond sender clock.
                if (++samples==6) {
                    tickUs = elapsedMs<=59 ? 8_333 : elapsedMs<=78 ? 11_111 : RenderClock.TICK_US;
                    elapsedMs = samples = 0;
                }
            }
            lastNumber = frame.number;
            lastSent = frame.sentMs;
            return tickUs;
        }
    }

    /** Estimate the local arrival slot of consecutive pictures.
     * Use only deltas on the sender's wrapping millisecond clock. An isolated
     * late packet must not add its delay to the rest of the stream. */
    static final class ArrivalClock {
        static final int MAX_HOLD_US = 4_000;
        private int lastNumber, lastSent, intervals;
        private long previousUs, slotUs, sourceError;
        private long tickUs = RenderClock.TICK_US;

        void cadence(long tick) {
            if (tick==tickUs) return;
            reset();
            tickUs = tick;
        }

        void reset() {
            lastNumber = intervals = 0;
            previousUs = slotUs = sourceError = 0;
        }

        long relaySlot(AvcFrame frame) { return relaySlot(frame,false); }

        // Keep unrounded local phase even at 144 Hz (2.4 refreshes per
        // 60 fps picture). A stall starts a new run without catch-up debt.
        long relaySlot(AvcFrame frame,boolean fast) {
            long now = frame.arrivedUs;
            long sent = (frame.sentMs-lastSent) & 0xffffffffL;
            boolean consecutive = !frame.key && lastNumber>0 && frame.number==lastNumber+1
                    && now>=previousUs && now-previousUs<(fast ? 50_000 : 80_000)
                    && (fast ? sent>=(tickUs<RenderClock.TICK_US ? 3 : 8) && sent<=25 : sent>=20 && sent<=48);
            lastNumber = frame.number;
            lastSent = frame.sentMs;
            previousUs = now;
            // The Mac stamp records packetization. Allow the writer to
            // alternate short and long intervals without reproducing jitter.
            long step = fast ? tickUs : Math.max(30_000,Math.min(36_000,sent*1000));
            long target = slotUs+step;
            if (!consecutive || target<=now) {
                slotUs = now;
                return 0;
            }
            // Drift back toward arrival time. A burst can't move the phase
            // of the entire sequence one or more frames into the future.
            long early = Math.min(target-now,fast ? tickUs : RenderClock.RELAY_HOLD_US);
            slotUs = now+early*7/8;
            return now+early;
        }

        // Zero means warmup, discontinuity, or a sparse source.
        long slot(AvcFrame frame) {
            long now = frame.arrivedUs;
            long sent = (frame.sentMs-lastSent) & 0xffffffffL;
            boolean consecutive = lastNumber>0 && frame.number==lastNumber+1
                    && now>=previousUs && now-previousUs<50_000 && sent<=32;
            lastNumber = frame.number;
            lastSent = frame.sentMs;
            previousUs = now;
            long step = tickUs;
            long error = now-(slotUs+step);
            sourceError += sent*1000-step;
            // Allow one uneven pair around a large IDR. Persistent low frame
            // rates and a burst after a long pause should render immediately.
            // Require three intervals near the expected cadence before locking.
            boolean wrongRate = intervals==2 && Math.abs(sourceError)>6_000;
            if (!consecutive || wrongRate || Math.abs(sourceError)>15_000 || Math.abs(error)>20_000) {
                intervals = 0;
                sourceError = 0;
                slotUs = now;
                return 0;
            }
            sourceError -= sourceError/32;
            slotUs += step + Math.max(-500,Math.min(500,error/8));
            if (intervals<3) intervals++;
            return intervals==3 ? slotUs : 0;
        }

        static long holdUs(long now, long slot, boolean key, boolean busy) {
            if (busy || key || slot<=now) return 0;
            return Math.min(MAX_HOLD_US,slot-now);
        }
    }

    /** Both clocks operate in local monotonic microseconds, without sleeping on
     * the codec thread. A Surface timeline is never carried across a reset. */
    static final class RenderClock {
        static final long TICK_US = 16_667;
        static final long BUDGET_US = 26_000;
        static final long RELAY_HOLD_US = 25_000;
        static final long RELAY_BUDGET_US = 32_000;
        boolean separatedPair;
        private long previous, base, phase, lastArrival;
        private long tickUs = TICK_US;
        private int grid;
        boolean aligned;
        private long steadyPhase;
        private int steadyGrid;
        boolean paced;

        void cadence(long tick) {
            if (tick==tickUs) return;
            changeMode();
            tickUs = tick;
        }

        void reset() {
            previous = base = phase = lastArrival = 0;
            separatedPair = false;
            grid = 0;
            aligned = false;
            steadyPhase = 0;
            steadyGrid = 0;
            paced = false;
        }

        static int periodUs(float hz) {
            if (Math.abs(hz-144)<=1) return 6_944;
            if (Math.abs(hz-120)<=1) return 8_333;
            if (Math.abs(hz-90)<=1) return 11_111;
            if (Math.abs(hz-60)<=0.5f) return 16_667;
            return 0;
        }

        static int relayPeriodUs(float hz) {
            return periodUs(hz);
        }

        // Only TL4 steady mode uses this path. Limit each frame separately:
        // a delayed frame never earns time for the rest of the stream.
        long relayTargetUs(long now, long assembled, long slot, boolean busy, long pulse, int period) {
            return relayTargetUs(now,assembled,slot,busy ? 2 : 0,pulse,period);
        }

        long relayTargetUs(long now, long assembled, long slot, int behind, long pulse, int period) {
            return relayTargetUs(now,assembled,slot,behind,pulse,period,false);
        }

        long relayTargetUs(long now, long assembled, long slot, int behind, long pulse, int period, boolean fast) {
            aligned = paced = separatedPair = false;
            if (behind>=2 || slot<=assembled || now-assembled>=20_000 || !fresh(now,pulse,period))
                return previous = Math.max(previous,now);
            // The Surface may still have a pending earlier presentation.
            // Split a pair even when its first deadline is in the future.
            // With one more output pending, leave room for the last picture.
            long budget = fast ? tickUs : RELAY_HOLD_US;
            if (behind==1) budget = Math.min(budget,12_000);
            // Avoid rounding a minor early arrival up by half a slow
            // display tick. Larger reservations are only for close pairs.
            if (slot-assembled<=11_000 && now-previous>=period)
                budget = Math.min(budget,10_000);
            long cap = Math.min(assembled+RELAY_BUDGET_US,now+budget);
            // With a successor already waiting, decoding and pacing share
            // one fast source tick. Don't add a second tick to a late output.
            if (fast && behind==1) cap = Math.min(cap,Math.max(now,assembled+tickUs));
            long aim = Math.min(cap,now+slot-assembled);
            long center = pulse-period/2;
            long target = center+Math.round((aim-center)/(double)period)*period;
            target = Math.min(cap,Math.max(now,target));
            if (previous>0 && now-previous<period*2L) {
                long spacing = period<12_000 && (!fast || tickUs*2>=period*3L) ? period*2L : period;
                long earliest = previous + (previous+spacing<=cap ? spacing : period);
                target = Math.max(target,Math.min(earliest,cap));
                separatedPair = target-previous>=period;
            }
            paced = target>now && target>previous;
            return previous = Math.max(previous,target);
        }

        static boolean fresh(long now, long pulse, int period) {
            return pulse>0 && pulse<=now && now-pulse<=500_000 && period>0;
        }

        // Keep a single monotonically increasing Surface clock across mode
        // changes. Only reset the phase of the policy being left.
        void changeMode() {
            long fence = previous;
            reset();
            previous = fence;
        }

        long steadyTargetUs(long now, long assembled, long slot, int pending,
                            long pulse, int period) {
            aligned = paced = false;
            if (!fresh(now,pulse,period)) {
                steadyGrid = 0;
                return targetUs(now,assembled,pending);
            }
            if (slot==0 || pending>=2 || now-assembled>=32_000 || now-slot>=32_000) {
                steadyGrid = 0;
                return previous = Math.max(previous,now);
            }
            // Choose a refresh near the predicted slot. Keep a half-refresh
            // margin to avoid placing the timestamp on the latch boundary.
            long aim = slot+(tickUs<TICK_US ? 12_000 : BUDGET_US);
            // Keep a fractional source phase when 120 fps runs on a 144 Hz
            // panel. Rounding the step itself would permanently lose cadence.
            long step = tickUs;
            boolean fractional = Math.abs(step-Math.round(step/(double)period)*period)>200;
            long next = steadyPhase+step;
            long gridPoint = pulse-period/2;
            if (period!=steadyGrid || Math.abs(next-aim)>12_000) {
                next = gridPoint+Math.round((aim-gridPoint)/(double)period)*period;
            } else if (!fractional) {
                // Slowly follow the measured panel phase, never a packet's
                // individual delay or the scheduling latency of the UI.
                long near = gridPoint+Math.round((next-gridPoint)/(double)period)*period;
                next += Math.max(-150,Math.min(150,near-next));
            }
            steadyGrid = period;
            steadyPhase = next;
            if (fractional) next = gridPoint+Math.round((next-gridPoint)/(double)period)*period;
            paced = true;
            long cap = Math.min(now+tickUs,assembled+32_000);
            return previous = Math.max(previous,Math.max(now,Math.min(cap,next)));
        }

        long targetUs(long now, long assembled, int pending, long pulse, int period) {
            aligned = false;
            if (!fresh(now,pulse,period)) {
                grid = 0;
                return targetUs(now,assembled,pending);
            }
            long delta = assembled-lastArrival;
            lastArrival = assembled;
            // Do not introduce an extra frame of latency when resuming from
            // idle, skipping a stale frame, switching modes or catching up.
            if (grid!=period || delta<=0 || delta>55_000 || pending>=2 || now-assembled>=32_000) {
                grid = period;
                base = assembled;
                phase = 0;
                return previous = Math.max(previous,now);
            }
            // Track the local assembly clock slowly. An isolated burst should
            // not shift all subsequent display deadlines by a refresh.
            base += tickUs;
            long residual = assembled-base;
            if (Math.abs(residual)>tickUs) base = assembled;
            else base += Math.max(-500,Math.min(500,residual/12));
            long budget = tickUs<TICK_US ? 12_000 : BUDGET_US;
            long desired = base+budget;
            phase += tickUs;
            if (Math.abs(phase-desired)>12_000) {
                phase = pulse+Math.round((desired-pulse)/(double)period)*period;
            }
            aligned = true;
            return previous = Math.max(previous,Math.max(now,Math.min(phase,now+budget)));
        }

        // Standard scheduling (v0.1.15) holds early outputs by at most one tick.
        long targetUs(long now, long assembled, int pending) {
            long next = previous+tickUs;
            if (previous==0 || next < now-8_000 || now-assembled >= 32_000 || pending>=2) {
                next = now;
            }
            // Two bursts may target the same refresh. Never go backwards
            // or hold on to a long train of obsolete display deadlines.
            previous = Math.max(previous,Math.max(now,Math.min(next,now+tickUs)));
            return previous;
        }
    }

    /** Worker-only state. A static desktop can leave a frame inside AVC indefinitely.
     * Only an attempted input that remains blocked can time out. */
    static final class DecodeWindow {
        private static final long NONE = Long.MIN_VALUE;
        private final long[] timestamps = new long[4];
        private final long[] slots = new long[4];
        private long completedSlot;
        private int count;
        private long lastInputUs, blockedSince = NONE;
        private boolean canRefresh = true, refreshPending;

        void reset() {
            count = 0;
            completedSlot = 0;
            blockedSince = NONE;
            canRefresh = true;
            refreshPending = false;
        }

        boolean pending() { return count>0; }
        int pendingCount() { return count; }
        boolean full() { return count==timestamps.length; }

        void queued(long timestamp, long nowUs, boolean key) {
            queued(timestamp,nowUs,key,0);
        }

        void queued(long timestamp, long nowUs, boolean key, long slotUs) {
            slots[count] = slotUs;
            timestamps[count++] = timestamp;
            lastInputUs = nowUs;
            blockedSince = NONE;
            refreshPending = false;
            // A refresh IDR must not itself trigger another refresh when idle.
            if (!key) canRefresh = true;
        }

        // No B-frames. A later output supersedes any missing earlier inputs. If a
        // vendor rewrites the timestamp, conservatively retire just one input.
        int completed(long timestamp) {
            completedSlot = 0;
            if (!pending()) return 0;
            int skipped = 0;
            for (int i=0;i<count;i++) {
                if (timestamps[i]==timestamp) { skipped = i; completedSlot = slots[i]; break; }
            }
            count -= skipped+1;
            System.arraycopy(timestamps,skipped+1,timestamps,0,count);
            System.arraycopy(slots,skipped+1,slots,0,count);
            blockedSince = NONE;
            return skipped;
        }

        long completedSlotUs() { return completedSlot; }

        boolean inputBlocked(long nowUs) {
            if (blockedSince==NONE) blockedSince = nowUs;
            return nowUs-blockedSince>=500_000;
        }

        boolean requestRefresh(long nowUs) {
            if (!canRefresh || !pending() || full() || nowUs-lastInputUs<200_000) return false;
            canRefresh = false;
            refreshPending = true;
            return true;
        }

        boolean optionalRefresh(boolean key) { return key && refreshPending; }

        // Keep polling for delayed output, but avoid waking every 3 ms on a still
        // desktop. Incoming data, token changes and shutdown wake the worker early.
        int idleWaitMs(long nowUs) {
            long idleUs = nowUs-lastInputUs;
            return idleUs<50_000 ? 0 : idleUs<500_000 ? 12 : 100;
        }
    }
}
