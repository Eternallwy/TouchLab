package dev.leo.touchlab;

import java.io.IOException;
import java.net.InetSocketAddress;
import java.nio.ByteBuffer;
import java.nio.channels.DatagramChannel;
import java.nio.channels.SelectionKey;
import java.nio.channels.Selector;
import java.security.GeneralSecurityException;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.BooleanSupplier;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReference;
import static dev.leo.touchlab.VideoWire.*;

/** One approved connection. All video IO, reassembly and callbacks run off the gesture thread. */
final class VideoClient {
    interface Listener {
        // The decoder owns this access unit. Both callbacks must return without waiting for it.
        void onFrame(byte[] annexB, boolean keyframe, int width, int height, int epoch, int frame, int sentMs);
        // 0 = Mac not sharing, 1 = sharing, 2 = hide old content until fresh confirmation.
        void onStatus(int state, int displayIndex, int displayCount, int epoch);
    }

    private final LiveWire.Invite invite;
    private final InetSocketAddress peer;
    private final long client;
    private final boolean mesh;
    private final boolean relay443;
    private final BooleanSupplier fast;
    private final Listener listener;
    private final VideoReorder frames;
    private final AtomicBoolean resync = new AtomicBoolean();
    private static final class Viewport {
        final int width, height, hz;
        Viewport(int width, int height, int hz) {
            this.width = width;
            this.height = height;
            this.hz = hz;
        }
    }
    private volatile Viewport viewport;
    // A decoder may hold the last picture of a still desktop. Nudging it
    // must not invalidate references or discard newly arriving motion.
    private static final class Still {
        final int epoch, frame;
        int attempts; // IO thread only
        Still(int epoch, int frame) { this.epoch = epoch; this.frame = frame; }
    }
    private final AtomicReference<Still> still = new AtomicReference<>();
    private final AtomicInteger requestedSwitch = new AtomicInteger();
    private volatile int switchableEpoch;
    private volatile Selector selector;
    private boolean started;
    private volatile boolean closed;
    private volatile int requests, stillRequests, repeatedRequests;
    private volatile long lastStatusAt, longestStatusGap;
    private volatile int statusTimeouts;
    private volatile int fullBatches, slowPolls, slowReads;
    private volatile long longestPoll, longestRead;
    private volatile String failure = "";

    VideoClient(LiveWire.Invite invite, int port, long client, Listener listener) {
        this(invite,port,client,listener,false);
    }

    VideoClient(LiveWire.Invite invite, int port, long client, Listener listener, boolean mesh) {
        this(invite,port,client,listener,mesh,false);
    }

    VideoClient(LiveWire.Invite invite, int port, long client, Listener listener, boolean mesh, boolean relay443) {
        this(invite,port,client,listener,mesh,relay443,()->false);
    }

    VideoClient(LiveWire.Invite invite, int port, long client, Listener listener, boolean mesh,
                boolean relay443, BooleanSupplier fast) {
        if (relay443 && !mesh) throw new IllegalArgumentException();
        this.fast = fast;
        this.invite = invite;
        this.mesh = mesh;
        this.relay443 = relay443;
        peer = new InetSocketAddress(invite.peer.getAddress(),port);
        this.client = client;
        this.listener = listener;
        frames = new VideoReorder(listener,relay443,fast);
    }

    synchronized void start() {
        if (started || closed) return;
        started = true;
        Thread t = new Thread(this::run,"TouchLab-Video-UDP");
        t.setDaemon(true);
        t.start();
    }

    void close() { closed = true; wake(); }
    // UI owns the dimensions. Publish them together even during rotation.
    void viewport(int width, int height, float refreshRate) {
        int hz = Math.round(refreshRate);
        if (closed || width<=0 || height<=0 || hz<=0 || hz>1000) return;
        Viewport old = viewport;
        if (old!=null && old.width==width && old.height==height && old.hz==hz) return;
        viewport = new Viewport(width,height,hz);
        wake();
    }
    void requestKeyframe() { resync.set(true); wake(); }
    void requestStill(int epoch, int frame) {
        if (closed || frame <= 0) return;
        still.set(new Still(epoch,frame));
        wake();
    }
    void switchDisplay() {
        int current = switchableEpoch;
        if (current != 0 && requestedSwitch.compareAndSet(0,current)) wake();
    }

    String report() {
        return "组帧 " + frames.delivered + " 帧，丢弃 " + frames.lost + " 帧，恢复 "
                + frames.recovered + " 片，请求关键帧 " + requests + " 次，其中静止补帧实际发送 "
                + stillRequests + " 次" + failure
                + (relay443 ? "\n443 恢复 · 同一进度重复请求 " + repeatedRequests + " 次，延时补齐预测帧 "
                        + frames.relaySavedP + " 帧，关键帧 " + frames.relaySavedIdr + " 帧。" : "")
                + "\n画面状态回执 · 最长间隔 " + longestStatusGap + " 毫秒，超时遮蔽 " + statusTimeouts + " 次。"
                + frames.reorderReport()
                + "\n画面接收 · 满 64 包 " + fullBatches + " 批，等待读取至少 30 ms 共 " + slowPolls
                + " 次，最长 " + longestPoll + " ms，单批处理至少 30 ms 共 " + slowReads
                + " 次，最长 " + longestRead + " ms。\n";
    }
    long statusAge(long t) {
        long seen = lastStatusAt;
        return seen == 0 ? -1 : Math.max(0,t-seen);
    }
    int recovered() { return frames.recovered; }

    private void wake() {
        Selector current = selector;
        if (current != null) current.wakeup();
    }

    private static long now() { return System.nanoTime()/1000000L; }

    // TL4 waits for the first assembled frame and each recovery IDR before
    // sending any references. Cover a whole batch with a single immediate ACK.
    // Coalesce bursts without delaying a regular 120 fps stream by a frame.
    static int feedbackInterval(boolean relay443,int state,int completed,int reported,int lastKeyFrame) {
        return feedbackInterval(relay443,state,completed,reported,lastKeyFrame,false);
    }

    static int feedbackInterval(boolean relay443,int state,int completed,int reported,int lastKeyFrame,boolean fast) {
        if (state==2) return 80;
        if (state!=1) return 200;
        if (!relay443 || completed<=reported) return 120;
        return reported==0 || lastKeyFrame>reported ? 0 : fast ? 6 : 25;
    }

    // Request one rapid retry in case the initial loss signal was dropped or
    // the sender was busy. After that, allow a relay round trip between asks.
    // Ordinary feedback (including lastCompleted and lost) never waits here.
    static final class KeyRequests {
        private long next;
        private int requested = -1;

        void reset(long t) { next = t; requested = -1; }

        boolean due(boolean relay443, long t, int completed) {
            return t>=next || (relay443 && requested!=completed);
        }

        boolean sent(boolean relay443, long t, int completed, boolean still) {
            boolean repeat = relay443 && !still && requested==completed;
            next = t + (relay443 && !still ? (repeat ? 320 : 120) : 110);
            requested = still ? -1 : completed;
            return repeat;
        }
    }

    // Confined to the video IO thread. Only the first arrival of a newer
    // frame measures transit. Later fragments include intentional pacing.
    static final class QueueSamples {
        // Monotone minimum deque. 10 s at 120 Hz uses at most 1200 slots.
        private static final int SLOTS = 2048, MAX_BYTES = 16_000_000;
        private final long[] arrival = new long[SLOTS];
        private final int[] transit = new int[SLOTS];
        private int head, count, epoch, frame, delay, bytes;
        private long start, newest;
        private boolean pending;

        void reset(int generation) {
            if (epoch != generation) frame = 0;
            epoch = generation;
            head = count = bytes = 0;
            pending = false;
        }

        void receive(Packet packet, int size, long t) {
            if (packet.status() || packet.epoch != epoch || epoch <= 0) return;
            if (count != 0 && (t < newest || t-newest > 500)) reset(epoch);
            if (count == 0 || t-start > 250) {
                start = t;
                bytes = 0;
                pending = false;
            }
            // Charge all authenticated data, including parity and repairs.
            // An oversized sample stays invalid until the interval ends.
            if (bytes <= MAX_BYTES) bytes += size;
            if (packet.frame <= frame) return;
            frame = packet.frame;
            newest = t;
            // Both timestamps are milliseconds modulo 2^32. Subtract
            // transits in 32 bits as well, cancelling the unknown clock
            // offset even when either counter crosses the wrap boundary.
            int sample = (int)t-packet.timestamp;
            while (count > 0 && t-arrival[head] > 10_000) {
                head = (head+1)%SLOTS;
                count--;
            }
            while (count > 0 && sample-transit[(head+count-1)%SLOTS] <= 0) count--;
            if (count == SLOTS) {
                head = (head+1)%SLOTS;
                count--;
            }
            int slot = (head+count++)%SLOTS;
            arrival[slot] = t;
            transit[slot] = sample;
            delay = Math.max(0,Math.min(5000,sample-transit[head]));
            pending = true;
        }

        ByteBuffer report(VideoWire wire, long seq, int generation, long t) throws GeneralSecurityException {
            if (generation != epoch || count == 0) return null;
            if (t < newest || t-newest > 500) {
                reset(epoch);
                return null;
            }
            long interval = t-start;
            if (interval < 100) return null;
            boolean send = interval <= 250 && pending && t-newest <= 120 && bytes > 0 && bytes <= MAX_BYTES;
            int received = bytes;
            start = t;
            pending = false;
            bytes = 0;
            return send ? wire.queueSample(seq,epoch,frame,delay,received,(int)interval) : null;
        }
    }

    private void run() {
        try (Selector selected = Selector.open(); DatagramChannel channel = DatagramChannel.open()) {
            selector = selected;
            channel.configureBlocking(false);
            channel.socket().setBroadcast(false);
            channel.socket().setReceiveBufferSize(2*1024*1024);
            channel.connect(peer);
            channel.register(selected,SelectionKey.OP_READ);
            new Link(channel).loop(selected);
        } catch (IOException | GeneralSecurityException | RuntimeException unavailable) {
            failure = "，画面通道异常 " + unavailable.getClass().getSimpleName();
            if (!closed) listener.onStatus(2,0,0,0);
        } finally {
            selector = null;
            switchableEpoch = 0;
            closed = true;
        }
    }

    private final class Link {
        private final VideoWire wire;
        private final DatagramChannel channel;
        private final ByteBuffer buffer = ByteBuffer.allocate(MAX_PACKET+1);
        // At 6 ms per fast ACK the two-second mesh status window needs
        // 334 slots, plus headroom for switches and recovery.
        private final long[] sentAt = new long[relay443 ? 512 : mesh ? 64 : 32];
        private Viewport reportedViewport;
        private int viewportEpoch;
        private long nextViewport;
        private long statusFloor;
        private int reportedFrame;
        private long sent, ack, lastReply = now(), lastSend = lastReply-200;
        private final KeyRequests keys = new KeyRequests();
        private final QueueSamples samples = relay443 ? new QueueSamples() : null;
        private long nextStill;
        private int state = -1, epoch, display, displays, newestEpoch;
        private boolean switching;

        Link(DatagramChannel channel) throws GeneralSecurityException {
            this.channel = channel;
            wire = new VideoWire(invite,client);
        }

        void loop(Selector selected) throws IOException, GeneralSecurityException {
            boolean deferred = false;
            while (!closed) {
                long t = now();
                checkTimeout(t);
                int requested = requestedSwitch.getAndSet(0);
                if (requested != 0 && requested == switchableEpoch) {
                    switching = true;
                    hide();
                    lastSend = t-200;
                }
                if (resync.getAndSet(false) && state == 1) {
                    frames.reset(epoch);
                    if (samples != null) samples.reset(epoch);
                }
                // Read queued repairs before declaring a loss. If a large
                // burst filled the batch, allow one immediate extra batch,
                // still checking leases and sending ordinary feedback.
                boolean full = readBatch();
                if (closed) return;
                long end = now();
                if (end-t >= 30) slowReads++;
                if (end-t > longestRead) longestRead = end-t;
                t = end;
                checkTimeout(t);
                if (resync.get() || requestedSwitch.get()!=0) continue;
                if (full) fullBatches++;
                deferred = full && !deferred;
                if (!deferred) frames.expire(t);
                Still tail = still.get();
                if (tail != null && (state != 1 || !frames.stationaryAt(tail.epoch,tail.frame))) {
                    still.compareAndSet(tail,null);
                    tail = null;
                }
                boolean due = !deferred && state == 1 && keys.due(relay443,t,frames.lastCompleted);
                // Give an eligible reference its single bounded repair attempt
                // before asking the Mac to discard the prediction chain.
                VideoReorder.Missing missing = !deferred && state==1 && !switching && epoch==newestEpoch
                        ? frames.missing(t) : null;
                boolean ask = due && missing==null && frames.wantsKey(t);
                boolean refresh = due && tail != null && t >= nextStill;
                // One missing feedback packet must fit within the Mac's
                // 360 ms video budget, including ordinary Wi-Fi jitter.
                int interval = feedbackInterval(relay443,state,frames.lastCompleted,reportedFrame,
                        frames.lastKeyFrame,fast.getAsBoolean());
                long deadline = lastSend+interval;
                Viewport current = viewport;
                boolean report = current!=null && (current!=reportedViewport || epoch!=viewportEpoch || t>=nextViewport);
                if (ask || refresh || report || missing!=null || t>=deadline || (newestEpoch>epoch && t-lastSend>=50)) {
                    feedback(t,ask,refresh ? tail : null,report ? current : null,missing);
                }
                if (full) continue;
                long start = now();
                // A short burst may be the last thing the Mac can send
                // before its window fills. Don't round its ACK up a full poll.
                boolean pending = relay443 && state==1 && frames.lastCompleted>reportedFrame && deadline>t;
                long poll = pending ? Math.min(10,deadline-start) : 10;
                long repair = frames.predictionDue(start);
                if (repair!=Long.MAX_VALUE) poll = Math.min(poll,repair-start);
                selected.select(Math.max(1,poll));
                selected.selectedKeys().clear();
                long wait = now()-start;
                if (wait >= 30) slowPolls++;
                if (wait > longestPoll) longestPoll = wait;
            }
        }

        private boolean readBatch() throws IOException, GeneralSecurityException {
            for (int n=0;n<64;n++) {
                if (closed || resync.get() || requestedSwitch.get()!=0) return false;
                buffer.clear();
                int size = channel.read(buffer);
                if (size == 0) return false;
                Packet p = wire.open(buffer.array(),size);
                if (p == null || closed) continue;
                long t = now();
                checkTimeout(t);
                if (p.status()) status(p,t);
                else if (p.epoch > newestEpoch) {
                    // Data is not a lease. Require a fresh echo for each display.
                    newestEpoch = p.epoch;
                    hide();
                } else if (state == 1 && p.epoch == epoch && p.display == display && p.displays == displays) {
                    if (samples != null) samples.receive(p,size,t);
                    frames.receive(p,t);
                }
            }
            return true;
        }

        private void checkTimeout(long t) {
            // A slow first subscription has no old content to hide. Once
            // showing a picture, keep the original one-second blackout.
            if (t-lastReply >= (mesh && state==-1 ? 2000 : 1000) && state != 2 && !closed) {
                statusTimeouts++;
                if (mesh) statusFloor=sent+1;
                hide();
            }
        }

        private void hide() {
            if (state == 2 || closed) return;
            switchableEpoch = 0;
            still.set(null);
            state = 2;
            frames.reset(epoch);
            if (samples != null) samples.reset(epoch);
            listener.onStatus(2,display,displays,epoch);
        }

        private void feedback(long t, boolean ask, Still tail, Viewport hint, VideoReorder.Missing missing)
                throws IOException, GeneralSecurityException {
            int flags = (ask || tail != null ? REQUEST_IDR : 0) | (switching ? SWITCH : 0);
            ByteBuffer packet = wire.feedback(sent+1,epoch,frames.lastCompleted,flags,frames.lost,frames.recovered);
            if (closed || channel.write(packet) != MIN_PACKET) return;
            sentAt[(int)(++sent % sentAt.length)] = t;
            reportedFrame=frames.lastCompleted;
            lastSend = t;
            // TLN1 refers only to this successfully sent TLC1. Never retain
            // a mask across batches, status changes or switch requests.
            if (missing!=null && !closed && !resync.get() && requestedSwitch.get()==0
                    && missing.epoch==epoch && channel.write(wire.missing(sent,epoch,missing.frame,
                            missing.base,missing.mask))==MIN_PACKET) {
                frames.requested(missing,now());
            }
            if (hint!=null && !closed &&
                    channel.write(wire.viewport(sent,epoch,hint.width,hint.height,hint.hz))==MIN_PACKET) {
                reportedViewport = hint;
                viewportEpoch = epoch;
                nextViewport = t+500;
            }
            if (ask || tail != null) {
                requests++;
                if (keys.sent(relay443,t,frames.lastCompleted,tail!=null)) repeatedRequests++;
            }
            if (tail != null) {
                // Coalesce brief pauses. Retry once if neither the extra IDR
                // nor any newer frame has arrived. Actual loss uses keys.
                nextStill = t+500;
                stillRequests++;
                if (++tail.attempts >= 2) still.compareAndSet(tail,null);
            }
            // TLQ1 is optional and never creates a challenge, makes the
            // channel active, or postpones ordinary feedback and repairs.
            if (samples != null && state == 1 && !switching && epoch == newestEpoch
                    && !closed && !resync.get() && requestedSwitch.get() == 0) {
                try {
                    ByteBuffer sample = samples.report(wire,sent,epoch,now());
                    if (sample != null) channel.write(sample);
                } catch (IOException | GeneralSecurityException ignored) {
                    // Do not retry an old measurement. The next TLC1 checks the link.
                }
            }
        }

        private void status(Packet p, long t) {
            // The last word echoes the low 32 bits of an actually sent feedback packet.
            long n = sent - (((int)sent-p.timestamp) & 0xffffffffL);
            if (n <= 0 || n < ack || n < statusFloor || sent-n >= sentAt.length
                    || t-sentAt[(int)(n % sentAt.length)] > (mesh ? 2000 : 600)
                    || p.epoch < newestEpoch) return;
            if (n == ack) {
                // A local start/stop may notify us with the previous echo. Hide at once,
                // but never renew the lease or show new content on a repeated echo.
                if (p.epoch > newestEpoch) {
                    newestEpoch = p.epoch;
                    hide();
                    lastSend = t-200;
                }
                return;
            }
            if (p.epoch == epoch && (p.display != display || p.displays != displays)) return;
            ack = n;
            if (lastStatusAt != 0) longestStatusGap = Math.max(longestStatusGap,t-lastStatusAt);
            lastStatusAt = t;
            lastReply = t;
            if (switching && p.epoch == epoch) return;
            int next = p.flags == SHARING ? 1 : 0;
            if (state == next && epoch == p.epoch) return;
            switching = false;
            newestEpoch = epoch = p.epoch;
            display = p.display;
            displays = p.displays;
            state = next;
            reportedFrame=0;
            frames.reset(epoch);
            if (samples != null) samples.reset(epoch);
            switchableEpoch = state == 1 && displays > 1 ? epoch : 0;
            // Confirm the new epoch promptly so the Mac can start sending its first IDR.
            still.set(null);
            nextStill = 0;
            keys.reset(t);
            if (!closed) listener.onStatus(state,display,displays,epoch);
        }
    }
}
