package dev.leo.touchlab;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.channels.DatagramChannel;
import java.nio.channels.SelectionKey;
import java.nio.channels.Selector;
import java.security.GeneralSecurityException;
import java.util.ArrayDeque;
import java.util.Iterator;
import java.util.function.BooleanSupplier;
import static dev.leo.touchlab.LiveWire.*;

/** A single, explicitly initiated foreground connection. All I/O and callbacks run on one worker. */
final class LiveClient {
    static final int WAITING = 1, CONNECTED = 2, CLOSED = 3;
    static final int BEGIN = 1, UPDATE = 2, END = LiveWire.END, CANCEL = LiveWire.CANCEL;
    static final int HORIZONTAL = 1, VERTICAL = 2;
    static final String ACTIVE_ACK = "手势回执";
    static final String COMPLETED = "已完成", RETRACTED = "已取消", ABORTED = "Mac 已中止本轮";
    static final String POINTER_ACK = "触控回执", POINTER_DONE = "触控已完成";
    static final String POINTER_CANCELLED = "触控已取消", POINTER_ABORTED = "Mac 已中止触控";
    static final String RECOVERING = "正在确认连接";
    static final String RECOVERED = "连接已恢复，请重新落指";
    // RECOVERING has no gesture progress. Keep the reason on the queued
    // callback so the UI can distinguish idle probes even after a fast reply.
    static final float IDLE_REFRESH = -2f;
    static final float UNKNOWN_REFRESH = -3f, RESOLVED_END = -4f, SEALED_END = -5f;
    // Pointer phases belong to the touch recognizer, not the three-finger packet types.
    static final int POINTER_BEGIN = 1, POINTER_UPDATE = 2, POINTER_FINISH = 3, POINTER_INTERRUPT = 4;
    private static final int MAX_PENDING = 4, MAX_QUEUED_MS = 150;
    // Pause actions immediately on a missing round trip. Keep only the approved
    // peer and its probes alive during a short interruption.
    private static final int REFRESH_MS = 330, LINK_TIMEOUT_MS = 6000;
    // Mesh registration and non-input heartbeats may cross a distant relay.
    // They can keep the picture connected, but cannot renew an input lease.
    private static final int MESH_PROBE_MS = 2000, INPUT_ACK_MS = 450;
    // TL4 only. A matching result may settle a sent swipe after the input
    // deadline. It cannot keep the link alive or grant permission to act.
    private static final int SWIPE_RECEIPT_MS = 800;
    // Schedule from transmission, not receipt. Otherwise even an unbroken
    // sequence of 200 ms round trips can repeatedly exhaust a 330 ms lease.
    private static final int IDLE_MS = 80, IDLE_RETRY_MS = 45;
    private static final int TERMINAL_MS = 300, RECEIPT_WAIT_MS = 150;
    private static final int ACTIVE_MS = 40, SWIPE_QUIET_MS = 100, SWIPE_RETRY_MS = 25;

    private static final int HOLD_LIMIT_MS = 30000, DRAG_CONTACT_MS = 1000;

    // Only fresh IDLE probes can cross a pause. Never retry a gesture or
    // increase the normal connected heartbeat rate.
    static int idleRetryMs(boolean recovering, long quietMs) {
        return recovering && quietMs < MESH_PROBE_MS ? 25 : IDLE_RETRY_MS;
    }

    static boolean strokeExpired(long heldMs, long endedMs, boolean drag) {
        return (!drag && heldMs >= HOLD_LIMIT_MS) || endedMs >= TERMINAL_MS;
    }

    // TL4 only. While the fingers rest, ask for a new ACTIVE echo sooner
    // after a gap. Never send an IDLE (it cancels a swipe on the Mac), or
    // duplicate a datagram here. The Go path already spaces copies by 25 ms.
    // The last wake-up may be for cancellation, not another transmission.
    static long heldSwipeWake(long lastSend, long inputAck) {
        long retry = Math.max(lastSend+SWIPE_RETRY_MS,inputAck+SWIPE_QUIET_MS);
        return Math.min(inputAck+REFRESH_MS,Math.min(lastSend+ACTIVE_MS,retry));
    }

    interface Listener {
        void onState(int state, String info, int rttMs, boolean live, float remoteProgress);
    }

    private static long now() { return System.nanoTime()/1000000L; }

    private static final class Stroke {
        final int id, axis;
        final long started = now();
        long lastContact = started;
        int position, terminal, epoch;
        Pointer pointer;
        boolean live;
        long ended, firstTerminalSent;
        long lastHeldSend, maxHeldGap;
        int lastHeldProgress;
        long progressRtt;
        boolean dirty = true, sentActive, acknowledged;
        // A rotation can replace END by CANCEL and reset firstTerminalSent.
        // Never lose the fact that an earlier terminal reached the wire.
        boolean terminalWritten;
        boolean needsNewMove;
        Stroke(int id, int axis) { this.id = id; this.axis = axis; }
        void end(int type) { terminal = type; ended = now(); firstTerminalSent = 0; }
        boolean drag() { return pointer != null && axis == DirectTouch.DRAG; }
        String actionName() {
            if (pointer==null) return "三指";
            switch (axis) {
                case DirectTouch.MOVE: return "单指移动";
                case DirectTouch.DRAG: return "拖动";
                case DirectTouch.TAP: return "点击";
                case DirectTouch.SCROLL: return "双指滚动";
                case DirectTouch.PINCH: return "双指缩放";
                default: return "其他";
            }
        }
        boolean expired(long t) { return strokeExpired(t-started,terminal == 0 ? -1 : t-ended,drag()); }
        boolean lostContact(long t) { return drag() && terminal == 0 && t-lastContact >= DRAG_CONTACT_MS; }

        int relayReceiptLimit() { return pointer==null ? SWIPE_RECEIPT_MS : INPUT_ACK_MS; }

        boolean receiptOnly(long t) {
            // Even a retry with a short RTT must obey the FIRST terminal's deadline.
            return pointer==null && firstTerminalSent!=0 && t-firstTerminalSent>=INPUT_ACK_MS;
        }

        // A fast swipe may have spent most of its lifetime behind the previous
        // tap and waiting for ACTIVE. Wait for the terminal already on the wire,
        // without extending its send window or the link/hold deadlines.
        long receiptWait(long t,boolean relay443) {
            if (firstTerminalSent == 0) return 0;
            long wait = relay443 ? relayReceiptLimit()
                    : Math.max(RECEIPT_WAIT_MS,Math.min(TERMINAL_MS,progressRtt+40));
            long until = firstTerminalSent+wait;
            return Math.max(0,(drag() ? until : Math.min(started+HOLD_LIMIT_MS,until))-t);
        }

        boolean matchesTerminal(Frame request,Frame reply) {
            if (request.stroke!=id || (reply.type!=FINISHED && reply.type!=ABORT)) return false;
            if (pointer==null) return request.type==terminal;
            return request.type==(terminal==END ? POINTER_END : POINTER_CANCEL);
        }
    }

    private final Listener listener;
    private boolean started, connected;
    private boolean pointers, remoteLive;
    private boolean refreshing, overflow;
    private long freshAfter, maxGap, lastAccepted, closedAt, lastInputAck;
    // Keep the timestamp for diagnostics even when permission is revoked.
    // This copy must never be used for input decisions.
    private long lastQualifiedAt;
    private int swipeProbes, heldTimeouts;
    private long swipeChanges, swipeRepeats;
    private long timeoutInputAge, timeoutReplyAge, timeoutSendGap;
    private int refreshes, recovered;
    private String lastCause;
    private String failureClass;
    // Bounded local diagnostics. Never store addresses, coordinates or frame contents.
    private final ArrayDeque<String> interruptions = new ArrayDeque<>();
    private long pairedAt;
    private int idleRetries, idleReplies, idleRefreshes;
    private int delayedTerminals, missedTerminals, lateSwipeReceipts;
    private int endQueries, recoveredDone, recoveredAbort;
    private int slowIdleHeld, slowProgressHeld;
    private int moveStops, moveResumed;
    private long longestTerminal;
    private final int[] idleTimes;

    private static int percentile(int[] times, int samples, int percent) {
        long left = (samples*(long)percent+99)/100;
        for (int i=0;i<times.length;i++) if ((left-=times[i])<=0) return i;
        return times.length-1;
    }
    private int idlePercentile(int percent) { return percentile(idleTimes,idleReplies,percent); }

    // Only accepted progress echoes. Keep heartbeats, retries of a terminal
    // action, and the time to decode a video frame out of this distribution.
    private static final class ProgressTimes {
        final int[] times = new int[451];
        int samples;
        void add(int ms) { if (ms>=0 && ms<times.length) { times[ms]++; samples++; } }
        String report(String label) {
            return samples==0 ? "" : label+"进度回执 "+samples+" 次，往返中位数 "
                    +percentile(times,samples,50)+" ms，P95 "+percentile(times,samples,95)
                    +" ms，最长 "+percentile(times,samples,100)+" ms。\n";
        }
    }
    private final ProgressTimes swipeTimes = new ProgressTimes(), dragTimes = new ProgressTimes(),
            scrollTimes = new ProgressTimes();
    private int pointerEpoch;
    private boolean product, allowSwipe;
    private int inputEpoch, lastTap;
    private long inputRevision;
    private long keyboardHeartbeat, keyboardAfter, lastKeyboardEcho;
    private boolean unknownRelease;

    synchronized void enableProduct() {
        if (started) throw new IllegalStateException();
        product = true;
    }
    synchronized boolean product() { return product; }
    synchronized long clientId() { return videoPeer; }
    synchronized int lastTap() { return lastTap; }
    synchronized long inputRevision() { return inputRevision; }
    synchronized long markKeyboardPause() {
        keyboardAfter = now();
        return keyboardHeartbeat;
    }
    synchronized long keyboardHeartbeat() { return keyboardHeartbeat; }

    // Count only distinct, fresh IDLE round trips. A burst of old replies
    // cannot replace a second heartbeat acknowledging the preceding echo.
    private void keyboardEcho(Frame request,Frame reply,long sentAt) {
        if (product && reply.live && sentAt > keyboardAfter && request.ack >= lastKeyboardEcho) {
            lastKeyboardEcho = reply.seq;
            keyboardHeartbeat++;
        }
    }
    synchronized boolean takeUnknownRelease() {
        boolean unknown = unknownRelease;
        unknownRelease = false;
        return unknown;
    }

    // Revocation and the worker's last pre-write check take the same lock.
    // A revoked stroke never gains the epoch of a subsequent selection.
    synchronized void target(int epoch, boolean swipe) {
        if (!product || epoch < 0) throw new IllegalStateException();
        if (epoch != inputEpoch || (allowSwipe && !swipe)) {
            if (!refreshing && !strokes.isEmpty() && strokes.peekFirst().terminalWritten)
                unknownRelease = true;
            clearStrokes(Drop.MODE);
            freshAfter = now();
            wake();
        }
        inputEpoch = epoch;
        allowSwipe = swipe && epoch != 0;
    }

    synchronized boolean canControl(int epoch) {
        return product && inputEpoch > 0 && inputEpoch == epoch && remoteLive
                && connected && !closing && !recovering() && !inputStale(now());
    }
    private volatile boolean closing;
    private volatile Selector selector;
    private Invite videoInvite;
    private int videoPort;
    private long videoPeer;
    private VideoClient videoChannel;
    // Preserve the next down while the preceding up is awaiting its acknowledgement.
    // Each stroke holds only its newest absolute position, never a list of stale samples.
    private final ArrayDeque<Stroke> strokes = new ArrayDeque<>();
    private int nextId;

    // One submission is a recognizer END, not a transport retry or a CANCEL.
    // Attribute a removal before UP to its original swipe when UP arrives.
    private enum Drop { PAUSED, NO_MATCH, INVALID, QUEUED, LATE, REFRESH, MODE, CLOSE, PROGRESS }
    private final int[] unsent = new int[Drop.values().length];
    private int submitted, queued, firstSent, finished, aborted, lastSwipe;
    private Drop removedBeforeUp;

    private void retire(Stroke s, Drop reason) {
        if (s.pointer!=null || s.firstTerminalSent!=0) return;
        if (s.terminal==END) unsent[reason.ordinal()]++;
        else if (s.terminal==0 && s.id==lastSwipe) removedBeforeUp=reason;
    }

    private void clearStrokes(Drop reason) {
        for (Stroke s : strokes) retire(s,reason);
        strokes.clear();
    }

    private String swipeReport() {
        return "三指发送 · 进度变化 "+swipeChanges+" 次，重复保活 "+swipeRepeats+" 次。\n"
                +"三指提交 · 收到 "+submitted+" 次，入队 "+queued+" 次，终点首发 "+firstSent
                +" 次，完成 "+finished+" 次，中止 "+aborted+" 次，已发未确认 "+(firstSent-finished-aborted)+" 次。\n"
                +"三指未发送 · 输入暂停 "+unsent[Drop.PAUSED.ordinal()]+" 次，无匹配 "+unsent[Drop.NO_MATCH.ordinal()]
                +" 次，参数无效 "+unsent[Drop.INVALID.ordinal()]+" 次，排队过期 "+unsent[Drop.QUEUED.ordinal()]
                +" 次，前序迟到 "+unsent[Drop.LATE.ordinal()]+" 次，恢复清队 "+unsent[Drop.REFRESH.ordinal()]
                +" 次，模式变更 "+unsent[Drop.MODE.ordinal()]+" 次，关闭 "+unsent[Drop.CLOSE.ordinal()]
                +" 次，进度中止 "+unsent[Drop.PROGRESS.ordinal()]+" 次。\n";
    }

    // The Mac's READY port stays pinned for refresh checks. Only a local mesh
    // session has a second loopback port to dial when opening the video socket.
    private final int localVideoPort;
    private final boolean relay443;
    private final BooleanSupplier fast;
    boolean relay443() { return relay443; }
    boolean fastVideo() { return relay443 && fast.getAsBoolean(); }
    LiveClient(Listener listener) { this(listener,0); }
    LiveClient(Listener listener,int localVideoPort) { this(listener,localVideoPort,false); }
    LiveClient(Listener listener,int localVideoPort,boolean relay443) {
        this(listener,localVideoPort,relay443,()->false);
    }
    LiveClient(Listener listener,int localVideoPort,boolean relay443,BooleanSupplier fast) {
        this.fast = fast;
        if (localVideoPort<0 || localVideoPort>65535 || (relay443 && localVideoPort==0))
            throw new IllegalArgumentException();
        this.listener = listener;
        this.localVideoPort = localVideoPort;
        this.relay443 = relay443;
        idleTimes=new int[(localVideoPort==0 ? INPUT_ACK_MS : MESH_PROBE_MS)+1];
    }

    synchronized boolean recovering() { return refreshing || overflow; }

    private boolean inputStale(long t) {
        if ((!product && localVideoPort==0) || !connected) return false;
        Stroke head = strokes.peekFirst();
        return lastInputAck==0 || t-lastInputAck>=REFRESH_MS || (relay443 && head!=null && head.receiptOnly(t));
    }
    synchronized boolean inputPaused() { return inputStale(now()); }

    // The view checks the DOWN time, including for a delayed UP or long-press timer.
    synchronized boolean acceptsDown(long ageMs) {
        return (!product || (remoteLive && inputEpoch > 0)) && connected && !closing && !recovering() && !inputPaused() && ageMs >= 0
                && (freshAfter == 0 || ageMs < now()-freshAfter);
    }

    synchronized String connectionReport() {
        if (lastAccepted == 0) return "";
        long t = closedAt == 0 ? now() : closedAt;
        long gap = Math.max(maxGap,t-lastAccepted);
        return "手势通道 · 最长无有效回执 "+gap+" 毫秒，恢复成功 "+recovered+"/"+refreshes+" 次。"
                +(lastCause == null ? "" : "最近触发原因为"+lastCause+"。")
                +(failureClass == null ? "" : "通道异常类型 "+failureClass+"。")
                +"空闲心跳补发 "+idleRetries+" 次。\n"
                +"空闲确认 "+idleRefreshes+" 次，正常心跳回执 "+idleReplies+" 次"
                +(idleReplies==0 ? "" : "，往返中位数 "+idlePercentile(50)+" 毫秒，P95 "+idlePercentile(95)+" 毫秒")+"。\n"
                +(localVideoPort==0 ? "" : "输入资格 · 当前有效 "+(!closing && !recovering() && !inputStale(t) ? 1 : 0)
                        +"，距上次有效输入回执 "+inputAge(t)+" 毫秒，距上次手势回执 "+(t-lastAccepted)+" 毫秒。\n"
                        +"三指保活 · 主动补发 "+swipeProbes+" 次，按住时超时 "+heldTimeouts
                        +" 次，最近超时输入回执年龄 "+timeoutInputAge+" 毫秒，手势回执年龄 "+timeoutReplyAge
                        +" 毫秒，发送最长间隔 "+timeoutSendGap+" 毫秒。\n")
                +(relay443 ? "公网终点回执 · 停发后收到 "+delayedTerminals+" 次，超时 "+missedTerminals
                        +" 次，首发至回执最长 "+longestTerminal+" 毫秒。\n"
                        +"公网三指终点 · 超过 450 毫秒后确认 "+lateSwipeReceipts+" 次。\n"
                        +"三指结果查询 · 发起 "+endQueries+" 次，完成 "+recoveredDone+" 次，中止 "+recoveredAbort
                        +" 次，未确认 "+(endQueries-recoveredDone-recoveredAbort)+" 次。\n"
                        +"公网单指移动 · 停发 "+moveStops+" 次，新心跳确认 "+moveResumed+" 次。\n"
                        +"公网迟到回执 · 保留原有效期，心跳 "+slowIdleHeld+" 次，进度 "+slowProgressHeld+" 次。\n" : "")
                +swipeTimes.report("三指")+dragTimes.report("拖动")+scrollTimes.report("双指滚动")
                +swipeReport()
                +(interruptions.isEmpty() ? "" : String.join("\n",interruptions)+"\n");
    }

    private long inputAge(long t) { return lastQualifiedAt==0 ? 0 : t-lastQualifiedAt; }

    private void recordInterruption(long t, Stroke head, String cause) {
        long videoAge = videoChannel == null ? -1 : videoChannel.statusAge(t);
        String stage = head == null ? "空闲" : head.terminal == 0 ? "手势中" :
                head.firstTerminalSent != 0 ? "等待终点回执" :
                head.terminalWritten ? "原终点已发，取消未发" : "尚未发出终点";
        String moveDetail = "";
        if (head!=null && head.pointer!=null && head.axis==DirectTouch.MOVE) {
            moveDetail = " · 队列 "+strokes.size()+" 笔 · "
                    +(head.terminal==0 ? "移动中" : head.terminal==CANCEL ? "取消" : "抬手")
                    +(head.sentActive ? " · 已发进度" : " · 未发进度")
                    +" · "+moveQueue().label;
        }
        if (interruptions.size() == 12) interruptions.removeFirst();
        interruptions.addLast("连接后 "+(t-pairedAt)+" 毫秒 · "
                +(head==null ? "" : head.actionName()+" · ")+stage+" · "+cause
                +" · 距上次手势回执 "+(t-lastAccepted)+" 毫秒"
                +(localVideoPort==0 ? "" : " · 距上次有效输入回执 "+inputAge(t)+" 毫秒")
                +(videoAge < 0 ? "" : " · 距上次画面状态回执 "+videoAge+" 毫秒")+moveDetail);
    }

    // Called under the connection lock. A queued tap or gesture, a display
    // change, or even one previous END/CANCEL makes a short probe unsafe.
    private enum MoveQueue {
        UNSENT("同屏纯移动，未发过终点"), TERMINAL("已发过终点"), MIXED("混合操作"), CHANGED("模式或屏幕变化");
        final String label;
        MoveQueue(String label) { this.label=label; }
    }

    private MoveQueue moveQueue() {
        for (Stroke s : strokes) {
            if (s.pointer==null || s.axis!=DirectTouch.MOVE) return MoveQueue.MIXED;
            if (s.terminalWritten) return MoveQueue.TERMINAL;
            if (s.live!=remoteLive || s.pointer.epoch!=pointerEpoch) return MoveQueue.CHANGED;
        }
        return MoveQueue.UNSENT;
    }

    private void overload() {
        overflow = true;
        clearStrokes(Drop.REFRESH);
        wake();
    }

    // Each approved peer gets at most one independent video subscription.
    // The subscription never handles or queues control packets.
    synchronized VideoClient video(VideoClient.Listener listener) {
        if (!connected || closing || videoPort == 0 || videoChannel != null) return null;
        videoChannel = new VideoClient(videoInvite,localVideoPort==0 ? videoPort : localVideoPort,
                videoPeer,listener,localVideoPort!=0,relay443,this::fastVideo);
        return videoChannel;
    }

    synchronized void connect(String pairing) {
        if (started || closing) return;
        started = true;
        Thread t = new Thread(() -> run(pairing),"TouchLab-UDP");
        t.setDaemon(true);
        t.start();
    }

    synchronized void motion(int phase, int axis, float progress) {
        if (phase==BEGIN) { lastSwipe=0; removedBeforeUp=null; }
        if (phase==END) submitted++;
        if (!connected || closing || recovering() || inputPaused() || (product && (!remoteLive || inputEpoch == 0 || !allowSwipe))) {
            if (phase==BEGIN) removedBeforeUp=Drop.PAUSED;
            if (phase==END) unsent[(removedBeforeUp==null ? Drop.PAUSED : removedBeforeUp).ordinal()]++;
            return;
        }
        Stroke s = strokes.peekLast();
        if (phase == BEGIN) {
            if (s != null && s.terminal == 0) s.end(CANCEL);
            if (axis != HORIZONTAL && axis != VERTICAL) { wake(); return; }
            if (strokes.size() >= MAX_PENDING) cancelPointers();
            if (strokes.size() >= MAX_PENDING) { overload(); return; }
            if (nextId == Integer.MAX_VALUE) { close(); return; }
            Stroke next = new Stroke(++nextId,axis);
            next.epoch = inputEpoch;
            strokes.addLast(next);
            lastSwipe=nextId;
        } else if (s != null && s.pointer == null && s.terminal == 0) {
            if (axis != s.axis || !Float.isFinite(progress) || Math.abs(progress) > 1f) {
                if (phase==END) unsent[Drop.INVALID.ordinal()]++;
                else removedBeforeUp=Drop.INVALID;
                s.end(CANCEL);
            } else {
                s.position = Math.round(progress * SCALE);
                s.dirty = true;
                if (phase==UPDATE && s.needsNewMove) s.lastContact=now();
                if (phase != UPDATE) s.end(phase == END && Math.abs(progress) >= .5f ? END : CANCEL);
                if (phase==END) {
                    if (s.terminal==END) queued++;
                    else unsent[Drop.INVALID.ordinal()]++;
                }
            }
        } else if (phase==END) {
            unsent[(removedBeforeUp==null ? Drop.NO_MATCH : removedBeforeUp).ordinal()]++;
        }
        wake();
    }

    synchronized boolean pointerSupported() { return connected && pointers && !closing; }

    // Repeated UDP packets alone must not keep a button pressed if the UI
    // thread freezes. A resting fingertip can renew without sending any MOVE.
    synchronized boolean confirmDrag() {
        Stroke s = strokes.peekLast();
        long t = now();
        if (s == null || !s.drag() || s.terminal != 0 || s.lostContact(t) || inputStale(t)) return false;
        s.lastContact = t;
        return true;
    }

    synchronized void pointer(int kind, int phase, int epoch, boolean live, float x, float y, float u, float v) {
        if (!pointerSupported() || recovering() || inputPaused() || live != remoteLive || epoch <= 0 || epoch < pointerEpoch) return;
        if (product && !canControl(epoch)) return;
        Pointer p = Pointer.sample(kind,epoch,x,y,u,v);
        if (epoch > pointerEpoch) {
            cancelPointers();
            pointerEpoch = epoch;
        }
        Stroke s = strokes.peekLast();
        boolean tap = kind == 1;
        if (tap || phase == POINTER_BEGIN) {
            if (p == null || (tap && phase != POINTER_FINISH)) return;
            if (s != null && s.terminal == 0) s.end(CANCEL);
            if (strokes.size() >= MAX_PENDING) { overload(); return; }
            if (nextId == Integer.MAX_VALUE) { close(); return; }
            s = new Stroke(++nextId,kind);
            s.live = live;
            s.pointer = p;
            if (tap) { s.end(END); lastTap = s.id; }
            strokes.addLast(s);
        } else {
            if (s == null || s.pointer == null || s.terminal != 0 || s.axis != kind
                    || s.pointer.epoch != epoch || s.live != live) return;
            long t = now();
            if (s.lostContact(t) || p == null || p.x != s.pointer.x || p.y != s.pointer.y
                    || (phase != POINTER_UPDATE && phase != POINTER_FINISH)) {
                s.end(CANCEL);
            } else {
                s.lastContact = t;
                s.pointer = p;
                s.dirty = true;
                if (phase == POINTER_FINISH) s.end(END);
            }
        }
        wake();
    }

    // On blur, rotation or a mode change, never replay queued taps or start a new drag.
    // A drag already sent still needs an explicit release, even without an active echo.
    synchronized void cancelPointers() {
        for (Iterator<Stroke> it = strokes.iterator(); it.hasNext();) {
            Stroke s = it.next();
            if (s.pointer == null) continue;
            // Rotation must not reset the 300 ms send deadline while waiting
            // passively for a previous pointer release on the relay.
            if (!s.sentActive || (relay443 && s.expired(now()))) it.remove();
            else if (relay443 && s.terminal==END) {
                // Changing an in-flight UP to CANCEL does not buy another
                // 300 ms. Only a new CANCEL receipt can settle it passively.
                s.terminal = CANCEL;
                s.firstTerminalSent = 0;
            } else if (s.terminal != CANCEL) s.end(CANCEL);
        }
        wake();
    }

    synchronized void close() {
        if (!closing) closedAt = now();
        closing = true;
        refreshing = overflow = false;
        if (videoChannel != null) videoChannel.close();
        videoChannel = null;
        videoInvite = null;
        clearStrokes(Drop.CLOSE);
        wake();
    }

    private void wake() {
        Selector current = selector;
        if (current != null) current.wakeup();
    }

    private void run(String pairing) {
        String result;
        try {
            Invite invite = new Invite(pairing);
            if (localVideoPort!=0 && (!invite.peer.getAddress().isLoopbackAddress()
                    || localVideoPort==invite.peer.getPort())) throw new IllegalArgumentException();
            try (Selector selected = Selector.open(); DatagramChannel channel = DatagramChannel.open()) {
                selector = selected;
                channel.configureBlocking(false);
                channel.socket().setBroadcast(false);
                channel.connect(invite.peer);
                channel.register(selected,SelectionKey.OP_READ);
                result = new Link(invite,channel).loop(selected);
            }
        } catch (IOException | GeneralSecurityException | RuntimeException unavailable) {
            // Never put exception text (which could include a peer address) into a report.
            if (!connected && unavailable instanceof IllegalArgumentException)
                result = "配对信息无效，请核对 Mac 上的局域网地址、端口和配对码";
            else if (!connected) result = "连接失败，请检查两端网络及 Mac 的接收状态";
            else {
                synchronized (this) { failureClass = unavailable.getClass().getSimpleName(); }
                result = unavailable instanceof IOException ? "手势通道收发失败，请检查网络"
                        : "手势通道发生异常，本次控制已结束";
            }
        } finally {
            selector = null;
            close();
        }
        listener.onState(CLOSED,result,-1,false,0);
    }

    private final class Link {
        private final LiveWire wire;
        private final Invite invite;
        private final DatagramChannel channel;
        private final long client;
        private final ByteBuffer buffer = ByteBuffer.allocate(SIZE+1);
        private final Frame[] history = new Frame[256];
        private final long[] sentAt = new long[history.length];
        private long sent, received, maxAck;
        private long lastReply = now(), nextPing = lastReply, start = lastReply;
        private long nextActive, lastActive, nextTerminal;
        private long refreshFloor, readyAt, idleProbeFloor, firstIdleEcho;
        private long lastIdle;
        private int current, helloAttempts;
        private int capability = product ? 3 : 2;
        private boolean waiting, bye;
        private float refreshReason;
        private int queryStroke, queryReply;
        private final int probeMs = localVideoPort==0 ? REFRESH_MS : MESH_PROBE_MS;

        Link(Invite invite, DatagramChannel channel) throws GeneralSecurityException {
            this.invite = invite;
            this.channel = channel;
            wire = new LiveWire(invite);
            client = wire.clientId();
        }

        String loop(Selector selected) throws IOException, GeneralSecurityException {
            if (!closing) listener.onState(WAITING,"正在联系 Mac…",-1,false,0);
            while (!closing) {
                long t = now();
                if (bye) return "Mac 已停止接收";
                if (!connected && t - start >= 60000) return disconnect("确认超时，请重新配对");
                if (t - lastReply >= (connected ? LINK_TIMEOUT_MS : 5500))
                    return disconnect(connected ? "连接中断，超过 6 秒未收到有效回执，请重新配对"
                            : localVideoPort!=0 ? "Mac 未响应，请核对远程配对码及两端网络"
                            : "Mac 未响应，请核对配对码并确认在同一局域网");
                long delay = dispatch();
                if (closing) break;
                if (connected) delay = Math.min(delay,lastReply+(refreshing ? LINK_TIMEOUT_MS : probeMs)-now());
                if (product && connected && !refreshing && localVideoPort!=0 && lastInputAck!=0)
                    delay = Math.min(delay,lastInputAck+REFRESH_MS-now());
                selected.select(Math.max(1,delay));
                selected.selectedKeys().clear();
                for (int n=0; n<32 && !closing && !bye; n++) {
                    buffer.clear();
                    int size = channel.read(buffer);
                    if (size == 0) break;
                    receive(wire.open(buffer.array(),size));
                }
            }
            return disconnect("已断开");
        }

        private String disconnect(String reason) {
            if (sent > 0) {
                // Preserve the original reason even if the route is already gone.
                try {
                    for (int i=0;i<3;i++) write(BYE,0,0,0,false,null);
                } catch (IOException | GeneralSecurityException ignored) {
                    // The Mac also cancels on silence.
                }
            }
            return reason;
        }

        // The first packet after a gap may quote a pre-pause Mac response.
        // Drop the queue before sending IDLE, which can cancel a gesture.
        // Called under the connection lock on both dispatch and receive.
        private boolean pauseProduct(long t,Stroke head) {
            if (!product || localVideoPort==0 || !connected || refreshing || overflow
                    || idleProbeFloor!=0 || t-lastReply>=probeMs
                    || (head!=null && t-head.started>=HOLD_LIMIT_MS)
                    || (!inputStale(t) && (head==null || !head.expired(t)))) return false;
            recordInterruption(t,head,"输入停发，等待新心跳");
            unknownRelease |= head!=null && head.terminalWritten;
            clearStrokes(Drop.PAUSED);
            current = 0;
            lastInputAck = firstIdleEcho = 0;
            idleProbeFloor = sent+1;
            nextPing = t;
            return true;
        }

        // A missed terminal confirmation says nothing about whether the Mac already
        // applied the action. Retire every in-flight input before probing again.
        private boolean beginRefresh(long t) {
            synchronized (LiveClient.this) {
                if (closing || !connected || refreshing) return false;
                Stroke head = strokes.peekFirst();
                if (pauseProduct(t,head)) return false;
                // The view may have cancelled the MOVE at the same 330 ms
                // boundary. An unsent CANCEL still carries no button state.
                // Discard all same-display moves before probing with a new IDLE.
                if (relay443 && !overflow && head!=null && t-head.started<HOLD_LIMIT_MS
                        && t-lastReply<probeMs && (inputStale(t) || head.expired(t)) && moveQueue()==MoveQueue.UNSENT) {
                    recordInterruption(t,head,"移动停发，等待新心跳");
                    moveStops++;
                    clearStrokes(Drop.REFRESH);
                    current=0;
                    lastInputAck=0;
                    idleProbeFloor=sent+1;
                    nextPing=t;
                    return false;
                }
                if (overflow) lastCause = "手势队列拥堵";
                else if (head != null && head.expired(t) && head.receiptWait(t,relay443)==0) {
                    if (!head.drag() && t-head.started >= HOLD_LIMIT_MS) lastCause = "单次手势持续 30 秒";
                    else if (relay443 && head.firstTerminalSent!=0) {
                        missedTerminals++;
                        lastCause = "终点首发后 "+head.relayReceiptLimit()+" 毫秒未确认";
                    } else lastCause = "松手后 300 毫秒未确认";
                } else if (t-lastReply >= probeMs || (head!=null && inputStale(t)
                        && !(relay443 && head.receiptWait(t,true)>0))) {
                    lastCause = "手势回执中断";
                    if (localVideoPort!=0 && head!=null && head.pointer==null && head.terminal==0) {
                        heldTimeouts++;
                        timeoutInputAge=inputAge(t);
                        timeoutReplyAge=t-lastAccepted;
                        // Include the silent tail, excluding time queued behind a previous UP.
                        timeoutSendGap=head.lastHeldSend==0 ? 0 : Math.max(head.maxHeldGap,t-head.lastHeldSend);
                    }
                } else return false;
                recordInterruption(t,head,lastCause);
                idleProbeFloor=firstIdleEcho=0;
                refreshReason = head == null && !overflow ? IDLE_REFRESH :
                        head != null && head.terminalWritten ? UNKNOWN_REFRESH : 0;
                if (refreshReason == IDLE_REFRESH) idleRefreshes++;
                // Never query a queued, unsent or superseded release. Discard
                // the action itself and keep only its per-session identifier.
                queryStroke = relay443 && head!=null && head.pointer==null
                        && head.terminal==END && head.firstTerminalSent!=0 ? head.id : 0;
                if (queryStroke != 0) endQueries++;
                queryReply = 0;
                refreshes++;
                refreshing = true;
                if (product) target(0,false);
                overflow = false;
                clearStrokes(Drop.REFRESH);
                current = 0;
                refreshFloor = sent+1;
                readyAt = nextPing = 0;
                return true;
            }
        }

        // Reconfirm the same approved UDP session, then obtain an idle echo.
        // No command is replayed, no new peer or video port is ever accepted.
        private long refresh(long t) throws IOException, GeneralSecurityException {
            if (t < nextPing) return nextPing-t;
            // Give the first IDLE a full valid round trip. Rotating on the
            // third 90 ms retry used to discard valid 270–329 ms echoes.
            if (readyAt != 0 && t-readyAt >= probeMs) {
                readyAt = 0;
                refreshFloor = sent+1;
            }
            if (readyAt == 0) write(HELLO,0,0,capability,false,null);
            else write(IDLE,0,0,0,false,null);
            nextPing = t+90;
            return nextPing-t;
        }

        // Return milliseconds until the next heartbeat, repeat, or terminal retry.
        private long dispatch() throws IOException, GeneralSecurityException {
            if (beginRefresh(now()))
                listener.onState(CONNECTED,RECOVERING,-1,remoteLive,refreshReason);
            if (refreshing) return refresh(now());
            long t;
            int type, axis = 0, id = 0, position = 0;
            boolean live = false, probe = false;
            Pointer pointer = null;
            long due;
            synchronized (LiveClient.this) {
                t = now();
                if (closing || overflow) return 1;
                Stroke s = strokes.peekFirst();
                // An unsent cancellation must not synthesize a press. Do not drain a
                // burst of outdated commands after a lost acknowledgement.
                while (s != null && !s.sentActive && ((s.pointer != null && s.terminal == CANCEL)
                        || ((s.id != current || s.needsNewMove) && t-s.started >= MAX_QUEUED_MS))) {
                    // After a confirmed MOVE cancellation an old BEGIN is
                    // unusable. Only a new sample from still-held fingers can
                    // start this stroke. Send idle probes while waiting.
                    if (s.needsNewMove && s.terminal==0) {
                        if (s.lastContact==0 || t-s.lastContact>=MAX_QUEUED_MS) s=null;
                        break;
                    }
                    retire(s,Drop.QUEUED);
                    strokes.removeFirst();
                    s = strokes.peekFirst();
                }
                if (s == null) {
                    current = 0;
                    if (nextPing > t) return nextPing - t;
                    type = connected ? IDLE : HELLO;
                    // Probe pointer + video, video only, then legacy gestures. Pin a
                    // capability once the Mac has acknowledged its HELLO.
                    if (type == HELLO) {
                        // Every mesh-capable host supports capability 2. A retry at
                        // 600 ms must not disable the screen while READY is in flight.
                        if (!product && !waiting && localVideoPort==0) capability = Math.max(0,2-helloAttempts++/2);
                        position = capability;
                    }
                    // Only an unanswered heartbeat needs the shorter interval.
                    // A gesture always takes precedence over idle traffic.
                    due = nextPing = t + (connected
                            ? idleRetryMs(product && idleProbeFloor!=0, t-lastReply) : 300);
                } else {
                    if (s.lostContact(t)) s.end(CANCEL);
                    if (s.expired(t) || (relay443 && inputStale(t))) return Math.max(1,s.receiptWait(t,relay443));
                    if (current != s.id) {
                        current = s.id;
                        lastActive = nextActive = nextTerminal = t-4;
                    }
                    // A commit needs an echo, even on a one-frame flick. Cancellation
                    // takes priority over retransmission of a now-obsolete position.
                    boolean tap = s.pointer != null && s.axis == 1;
                    if (tap || (s.terminal == END && s.acknowledged) || (s.terminal == CANCEL && s.sentActive)) {
                        if (nextTerminal > t) return nextTerminal - t;
                        type = s.terminal;
                        // Keep one fast retry for a dropped release. Later
                        // duplicates share an ordered stream with video.
                        due = nextTerminal = t + (relay443 && s.firstTerminalSent!=0
                                && t-s.firstTerminalSent>=30 ? 60 : 30);
                    } else {
                        long sendAt = s.dirty ? lastActive + 4 : nextActive;
                        boolean held = relay443 && s.pointer==null && s.terminal==0;
                        if (held && s.sentActive && !s.dirty) {
                            // A fresh echo can arrive before the scheduled wake.
                            // Re-evaluate the gap instead of firing a stale timer.
                            sendAt = heldSwipeWake(lastActive,lastInputAck);
                            probe = t < nextActive;
                        }
                        if (sendAt > t) return sendAt-t;
                        s.dirty = false;
                        type = ACTIVE;
                        lastActive = t;
                        nextActive = t + (s.terminal == 0 ? ACTIVE_MS : s.terminal == END ? 25 : 1);
                        due = held ? heldSwipeWake(t,lastInputAck) : nextActive;
                    }
                    id = s.id;
                    axis = s.axis;
                    position = type == ACTIVE && s.terminal == CANCEL ? 0 : s.position;
                    if (s.pointer != null) {
                        pointer = s.pointer;
                        live = s.live;
                        type = type == ACTIVE ? POINTER_ACTIVE : type == END ? POINTER_END : POINTER_CANCEL;
                    }
                }
            }
            if (!closing) write(type,axis,id,position,live,pointer,probe);
            return due-t;
        }

        private void write(int type, int axis, int stroke, int position, boolean live, Pointer pointer)
                throws IOException, GeneralSecurityException {
            write(type,axis,stroke,position,live,pointer,false);
        }

        private void write(int type, int axis, int stroke, int position, boolean live, Pointer pointer, boolean probe)
                throws IOException, GeneralSecurityException {
            long helloQuery = queryStroke==0 ? 0 : QUERY_END | queryStroke;
            int epoch = 0;
            if (product && stroke != 0 && pointer == null) synchronized (LiveClient.this) {
                Stroke head = strokes.peekFirst();
                if (head == null || head.id != stroke || head.epoch == 0 || head.epoch != inputEpoch) return;
                epoch = head.epoch;
            }
            Frame f = new Frame(type,axis,live,client,++sent,type==HELLO ? helloQuery : received,stroke,position,pointer,epoch);
            ByteBuffer payload = ByteBuffer.wrap(wire.seal(f));
            synchronized (LiveClient.this) {
                if (closing && type != BYE) return;
                Stroke current = null;
                if (stroke != 0) {
                    // Encryption runs off-lock. Rotation can cancel this stroke in the meantime.
                    current = strokes.peekFirst();
                    if (current == null || current.id != stroke || current.expired(now()) ||
                            (pointer != null && current.terminal == CANCEL && type != POINTER_CANCEL)) return;
                    if (probe && (current.terminal!=0 || current.dirty || current.position!=position)) return;
                    if (current.needsNewMove && !current.sentActive && (current.terminal!=0
                            || current.lastContact==0 || now()-current.lastContact>=MAX_QUEUED_MS
                            || current.position!=position)) return;
                }
                if (stroke!=0 && inputStale(now())) return;
                if (product && stroke != 0 && (!canControl(pointer == null ? epoch : pointer.epoch)
                        || (pointer == null && !allowSwipe))) return;
                if (channel.write(payload) != payload.capacity()) return;
                int slot = (int)(sent % history.length);
                history[slot] = f;
                sentAt[slot] = now();
                if (type == IDLE && !refreshing) {
                    if (lastIdle > maxAck) idleRetries++;
                    lastIdle = f.seq;
                }
                if (current != null) {
                    if (type==ACTIVE && current.terminal==0) {
                        // Compare only successfully written, quantized progress within
                        // this stroke. A zero BEGIN is neither movement nor a repeat.
                        if (position!=current.lastHeldProgress) swipeChanges++;
                        else if (current.sentActive) swipeRepeats++;
                        current.lastHeldProgress=position;
                    }
                    if (type==ACTIVE && current.terminal==0 && localVideoPort!=0) {
                        if (probe) swipeProbes++;
                        if (current.lastHeldSend!=0)
                            current.maxHeldGap=Math.max(current.maxHeldGap,sentAt[slot]-current.lastHeldSend);
                        current.lastHeldSend=sentAt[slot];
                        // Don't catch up in a burst if encryption or a write was delayed.
                        if (relay443) {
                            lastActive=sentAt[slot];
                            nextActive=lastActive+ACTIVE_MS;
                        }
                    }
                    if (type == ACTIVE || type == POINTER_ACTIVE) current.sentActive = true;
                    else if (current.firstTerminalSent == 0) {
                        current.terminalWritten = true;
                        current.firstTerminalSent = sentAt[slot];
                        if (type==END) firstSent++;
                    }
                }
            }
        }

        private void receive(Frame f) {
            if (closing || f == null || f.client != client || f.seq <= received || f.ack < maxAck
                    || f.ack <= 0 || f.ack > sent || f.type < WAIT || f.type > READY_SEALED) return;
            int slot = (int)(f.ack % history.length);
            Frame request = history[slot];
            long t = now(), elapsed = t-sentAt[slot];
            if (request == null || request.seq != f.ack) return;
            boolean passive = localVideoPort!=0 && (request.type==HELLO || request.type==IDLE);
            boolean swipeResult = relay443 && (request.type==END || request.type==CANCEL)
                    && (f.type==FINISHED || f.type==ABORT);
            if (elapsed > (passive ? MESH_PROBE_MS : swipeResult ? SWIPE_RECEIPT_MS : INPUT_ACK_MS)) return;
            if (f.type == GOODBYE) { bye = true; return; }
            boolean queried = f.type==READY_FINISHED || f.type==READY_SEALED;
            if (queried) {
                // Match a single authenticated, outstanding recovery HELLO.
                // A result is never accepted as a gesture or an idle echo.
                if (!refreshing || queryStroke==0 || request.type!=HELLO || request.ack!=(QUERY_END | queryStroke)
                        || f.stroke!=queryStroke) return;
            } else if (request.stroke != f.stroke) return;
            if (connected && t-lastReply >= LINK_TIMEOUT_MS) return;
            boolean direct = request.pointer != null;
            if (queried || f.type == READY || f.type == WAIT) {
                if (product && (request.position != 3 || (f.type == WAIT ? f.axis != 0 || f.live : f.axis != 3 || f.position == 0))) return;
                if (request.type != HELLO || (!product && f.live && !connected) || f.position < 0 || f.position > 65535
                        || (!product && f.axis != 0 && !((f.type == READY || queried) && f.axis == 2 && request.position == 2 && f.position > 0))
                        || ((f.type == WAIT || request.position == 0) && f.position != 0)
                        || (localVideoPort==0 && f.position == invite.peer.getPort())) return;
            } else if (request.position != f.position || f.axis != (direct ? 0 : request.axis)) return;
            String info = f.live ? "Mac 实测" : "Mac 预演";
            float progress = f.position/(float)SCALE;
            synchronized (LiveClient.this) {
                if (closing || overflow) return;
                if (product && connected && !refreshing && t-lastReply>=probeMs) return;
                if (pauseProduct(t,strokes.peekFirst())) return;
                if (idleProbeFloor!=0) {
                    // Old IDLEs, queued progress and slow replies cannot
                    // renew any lease. Silence still escalates to HELLO.
                    if (f.ack<idleProbeFloor || request.type!=IDLE || f.type!=ECHO
                            || elapsed>=REFRESH_MS || t-lastReply>=probeMs) return;
                    if (product && (firstIdleEcho==0 || t-firstIdleEcho>=REFRESH_MS)) {
                        // Only move the sequence forward. The second IDLE must
                        // acknowledge this new reply before any fresh DOWN.
                        if (!f.live) target(0,false);
                        keyboardEcho(request,f,sentAt[slot]);
                        received = f.seq;
                        maxAck = f.ack;
                        idleProbeFloor = sent+1;
                        firstIdleEcho = nextPing = t;
                        return;
                    }
                    if (product && request.ack!=received) return;
                    idleProbeFloor=firstIdleEcho=0;
                    if (!product) moveResumed++;
                    freshAfter=t;
                }
                // Retire an interrupted gesture before any queued reply can
                // make its last coordinates eligible for retransmission.
                Stroke head = strokes.peekFirst();
                boolean stale = head!=null && inputStale(t);
                boolean receiptOnly = relay443 && head!=null && head.receiptOnly(t);
                boolean passiveEnd = relay443 && head!=null && (stale || head.expired(t));
                if (passiveEnd) {
                    // Only the matching END/CANCEL can settle this stroke.
                    // An older ACTIVE, IDLE or another stroke can never
                    // revive it, and even a recent retry has the same cutoff.
                    if (head.receiptWait(t,true)==0 || f.live!=remoteLive || !head.matchesTerminal(request,f)) return;
                } else if (stale) return;
                // Ordered relay replies often arrive in batches. A late echo is
                // evidence of connectivity only. It can neither revoke a recent
                // echo nor extend its original deadline, authorize a release or
                // bridge a mode change. A late terminal still retires the queue.
                boolean keepDeadline = relay443 && connected && !refreshing && !inputStale(t)
                        && f.live == remoteLive && f.type == ECHO && elapsed >= REFRESH_MS
                        && (request.type == IDLE || request.type == ACTIVE || request.type == POINTER_ACTIVE);
                if (refreshing) {
                    if (f.ack < refreshFloor || elapsed >= probeMs) return;
                    if (readyAt == 0) {
                        if (request.type != HELLO || request.position != capability || (f.type != READY && !queried)
                                || f.position != videoPort || f.axis != (product ? 3 : pointers ? 2 : 0)) return;
                        // A mode switch can race a query even when the swipe
                        // never reached the Mac. Accept the pinned handshake
                        // but discard the result, including across IDLE retries.
                        if (f.live!=remoteLive) queryStroke=0;
                        queryReply = queried && queryStroke!=0 ? f.type : 0;
                        // Only a matching new idle echo can end the interruption.
                        // READY alone never extends the link deadline or enables input.
                        received = f.seq;
                        maxAck = f.ack;
                        refreshFloor = sent+1;
                        readyAt = t;
                        nextPing = t;
                        return;
                    }
                    if (request.type != IDLE || f.type != ECHO) return;
                    if (queryStroke!=0 && f.live==remoteLive) {
                        if (queryReply==READY_FINISHED) {
                            finished++;
                            recoveredDone++;
                            progress=RESOLVED_END;
                        } else if (queryReply==READY_SEALED) {
                            aborted++;
                            recoveredAbort++;
                            progress=SEALED_END;
                        }
                    }
                    queryStroke = queryReply = 0;
                    freshAfter = t;
                    refreshing = false;
                    recovered++;
                    nextPing = sentAt[slot]+IDLE_MS;
                    info = RECOVERED;
                } else if (f.type == WAIT || f.type == READY) {
                    if (request.type != HELLO || connected) return;
                    if (f.type == WAIT) {
                        capability = request.position;
                        info = "请在 Mac 上确认本次连接";
                    } else {
                        videoInvite = invite;
                        videoPeer = client;
                        videoPort = f.position;
                        capability = request.position;
                        pointers = f.axis == (product ? 3 : 2);
                        pairedAt = t;
                        connected = true;
                        nextPing = t;
                    }
                } else {
                    if (!connected) return;
                    Stroke s = strokes.peekFirst();
                    if (request.type == IDLE) {
                        if (f.type != ECHO) return;
                        idleReplies++;
                        idleTimes[(int)elapsed]++;
                        // An older echo must not postpone a newer outstanding probe.
                        if (f.ack >= lastIdle) nextPing = sentAt[slot]+IDLE_MS;
                    } else if (s != null && f.stroke == s.id) {
                        if (f.type == ECHO && (request.type == ACTIVE || request.type == POINTER_ACTIVE)) {
                            if (!keepDeadline) {
                                s.acknowledged = true;
                                s.progressRtt = elapsed;
                            }
                            if (!direct) swipeTimes.add((int)elapsed);
                            else if (s.axis==DirectTouch.DRAG) dragTimes.add((int)elapsed);
                            else if (s.axis==DirectTouch.SCROLL) scrollTimes.add((int)elapsed);
                            info = direct ? POINTER_ACK : ACTIVE_ACK;
                        } else if (f.type == ABORT || f.type == FINISHED) {
                            strokes.removeFirst();
                            if (request.type==END && s.terminal==END && s.firstTerminalSent!=0) {
                                if (f.type==FINISHED) finished++; else aborted++;
                            } else retire(s,Drop.PROGRESS);
                            nextPing = sentAt[slot]+IDLE_MS;
                            if (relay443 && s.firstTerminalSent!=0 && s.matchesTerminal(request,f)) {
                                if (passiveEnd) delayedTerminals++;
                                if (receiptOnly) lateSwipeReceipts++;
                                longestTerminal = Math.max(longestTerminal,t-s.firstTerminalSent);
                                // A receipt can account for an old release but
                                // never authorize another queued action.
                                if (stale || elapsed>=REFRESH_MS) {
                                    clearStrokes(Drop.LATE);
                                    nextPing=t;
                                } else if (request.type==POINTER_CANCEL && s.axis==DirectTouch.MOVE
                                        && f.type==FINISHED && f.live==remoteLive) {
                                    Stroke next=strokes.peekFirst();
                                    if (next!=null && next.pointer==null && next.terminal==0
                                            && !next.sentActive && t-next.started>=MAX_QUEUED_MS) {
                                        next.needsNewMove=true;
                                        next.lastContact=0;
                                    }
                                }
                            }
                            if (direct) info = f.type == ABORT || request.type == POINTER_ACTIVE ? POINTER_ABORTED
                                    : request.type == POINTER_END ? POINTER_DONE : POINTER_CANCELLED;
                            else info = f.type == ABORT || request.type == ACTIVE ? ABORTED
                                    : request.type == END ? COMPLETED : RETRACTED;
                        } else return;
                    } else return;
                }
                if (remoteLive != f.live) {
                    remoteLive = f.live;
                    if (product && !remoteLive) target(0,false);
                    // No input, including queued three-finger gestures, crosses modes.
                    clearStrokes(Drop.MODE);
                    freshAfter = t;
                    nextPing = t;
                }
                if (connected) {
                    if (product || localVideoPort!=0) {
                        // A delayed idle reply proves reachability, never permission to
                        // replay an input. Require a new DOWN after a slow interval.
                        if (keepDeadline) {
                            if (request.type == IDLE) slowIdleHeld++;
                            else slowProgressHeld++;
                        } else if (stale || elapsed>=REFRESH_MS) lastInputAck=0;
                        else {
                            if (request.type == IDLE && f.type == ECHO) keyboardEcho(request,f,sentAt[slot]);
                            if (lastAccepted!=0 && inputStale(t)) {
                                freshAfter=t;
                                inputRevision++;
                            }
                            lastQualifiedAt=lastInputAck=t;
                        }
                    }
                    if (lastAccepted != 0) maxGap = Math.max(maxGap,t-lastAccepted);
                    lastAccepted = t;
                }
                received = f.seq;
                maxAck = f.ack;
                // A late swipe result advances ordering so duplicates are ignored.
                // The next fresh IDLE must requalify input and renew the link.
                if (!receiptOnly) lastReply = t;
            }
            if (f.type == WAIT && waiting) return;
            waiting = f.type == WAIT;
            listener.onState(connected ? CONNECTED : WAITING,info,(int)elapsed,f.live,progress);
        }
    }
}
