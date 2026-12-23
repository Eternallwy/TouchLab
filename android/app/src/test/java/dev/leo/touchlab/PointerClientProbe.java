package dev.leo.touchlab;

import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetSocketAddress;
import java.net.SocketAddress;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;
import static dev.leo.touchlab.LiveClient.*;
import static dev.leo.touchlab.GestureEngine.Action.*;

/** Synthetic two-display preview. Only the loopback test build supplies a matching invitation. */
public final class PointerClientProbe implements LiveClient.Listener, VideoClient.Listener {
    private final LiveClient client = new LiveClient(this);
    private final CountDownLatch connected = new CountDownLatch(1), closed = new CountDownLatch(1);
    private final CountDownLatch first = new CountDownLatch(1), switched = new CountDownLatch(1);
    private final CountDownLatch recovering = new CountDownLatch(1), recovered = new CountDownLatch(1);
    private final LinkedBlockingQueue<String> replies = new LinkedBlockingQueue<>();
    private final long deadline = System.nanoTime()+TimeUnit.SECONDS.toNanos(12);
    private volatile boolean closing;
    private volatile String failure;
    private volatile int sharing, firstEpoch, secondEpoch;
    private int display, displays, firstDisplay;
    private ReplyGap relay;
    private volatile int framesInGap;

    // Keep the video address and port in READY untouched. Relay only the
    // gesture socket, with the very same invitation on both sides. Start
    // losing replies AFTER the Mac confirms it applied the first tap.
    private final class ReplyGap extends Thread implements AutoCloseable {
        private final InetSocketAddress host;
        private final DatagramSocket socket;
        private final LiveWire wire;
        private final String invitation;
        private final CountDownLatch bye = new CountDownLatch(1);
        private volatile long started;
        private volatile int dropped;
        private volatile boolean refreshed;

        ReplyGap(String original) throws Exception {
            super("TouchLab-Test-Loopback");
            LiveWire.Invite offer = new LiveWire.Invite(original);
            host = offer.peer;
            if (!"127.0.0.1".equals(host.getAddress().getHostAddress()))
                throw new IllegalArgumentException("仅允许本机回环预演");
            wire = new LiveWire(offer);
            socket = new DatagramSocket(new InetSocketAddress(host.getAddress(),0));
            invitation = "TL1|127.0.0.1|" + socket.getLocalPort() + original.substring(original.lastIndexOf('|'));
            setDaemon(true);
        }

        boolean dropping() {
            return started != 0 && System.nanoTime()-started < TimeUnit.MILLISECONDS.toNanos(680);
        }

        @Override public void run() {
            SocketAddress tablet = null;
            long peer = 0, hello = 0, ready = 0, idle = 0;
            int port = 0, tap = 0;
            byte[] buffer = new byte[LiveWire.POINTER_SIZE+1];
            try {
                while (!socket.isClosed()) {
                    DatagramPacket packet = new DatagramPacket(buffer,buffer.length);
                    socket.receive(packet);
                    if (!packet.getAddress().equals(host.getAddress())) continue;
                    LiveWire.Frame f = wire.open(buffer,packet.getLength());
                    if (f == null) continue;
                    boolean reply = host.equals(packet.getSocketAddress());
                    if (tablet == null) {
                        if (reply || f.type != LiveWire.HELLO) continue;
                        tablet = packet.getSocketAddress();
                        peer = f.client;
                    }
                    check(!f.live && f.client == peer && (reply || tablet.equals(packet.getSocketAddress())),
                            "回环未保持同一预演会话及端点");
                    if (reply) {
                        if (started == 0 && f.type == LiveWire.FINISHED && tap != 0 && f.stroke == tap)
                            started = System.nanoTime();
                        if (dropping()) { dropped++; continue; }
                        if (f.type == LiveWire.READY) {
                            check(f.axis == 2 && f.position > 0,"未协商画面和直接触控");
                            if (port == 0) port = f.position;
                            check(port == f.position,"视频端口改变");
                            if (hello != 0 && f.ack == hello) ready = f.seq;
                        }
                        if (idle != 0 && f.type == LiveWire.ECHO && f.ack == idle) refreshed = true;
                    } else {
                        if (f.type == LiveWire.POINTER_END && f.axis == DirectTouch.TAP && tap == 0) tap = f.stroke;
                        if (started != 0 && f.type == LiveWire.HELLO) {
                            check(f.position == 2,"恢复时错误降级");
                            hello = f.seq;
                        }
                        if (ready != 0 && f.type == LiveWire.IDLE && f.ack == ready) idle = f.seq;
                        if (hello != 0 && f.stroke != 0)
                            check(refreshed && f.stroke > tap,"恢复前发出动作，或恢复后重放旧点按");
                    }
                    packet.setSocketAddress(reply ? tablet : host);
                    socket.send(packet);
                    if (!reply && f.type == LiveWire.BYE) bye.countDown();
                }
            } catch (Exception | AssertionError error) {
                if (!socket.isClosed()) {
                    failure = error.toString();
                    client.close();
                }
            }
        }

        @Override public void close() {
            socket.close();
        }
    }

    @Override public void onState(int state, String info, int rtt, boolean live, float progress) {
        if (live || (state == CLOSED && !closing)) {
            failure = live ? "仅允许本机预演" : info;
            client.close();
            connected.countDown();
            first.countDown();
            switched.countDown();
            recovering.countDown();
            recovered.countDown();
            replies.offer(POINTER_ABORTED);
        }
        if (state == CLOSED) closed.countDown();
        if (state == CONNECTED) {
            connected.countDown();
            if (RECOVERING.equals(info)) recovering.countDown();
            if (RECOVERED.equals(info)) recovered.countDown();
            if (COMPLETED.equals(info) || RETRACTED.equals(info) || ABORTED.equals(info)) replies.offer(info);
            if (POINTER_ACK.equals(info) || POINTER_DONE.equals(info)
                    || POINTER_CANCELLED.equals(info) || POINTER_ABORTED.equals(info)) replies.offer(info);
        }
    }

    @Override public void onStatus(int state, int index, int total, int epoch) {
        display = index;
        displays = total;
        sharing = state == 1 ? epoch : 0;
    }

    @Override public void onFrame(byte[] data, boolean key, int w, int h, int epoch, int frame, int sentMs) {
        if (epoch == firstEpoch && epoch == sharing && relay.dropping()) framesInGap++;
        if (!key || epoch != sharing || displays < 2) return;
        if (firstEpoch == 0) {
            firstDisplay = display;
            firstEpoch = epoch;
            first.countDown();
        } else if (epoch > firstEpoch && display != firstDisplay) {
            secondEpoch = epoch;
            switched.countDown();
        }
    }

    private void check(boolean ok, String what) {
        if (failure != null) throw new AssertionError(failure);
        if (!ok) throw new AssertionError(what);
    }

    private void await(CountDownLatch latch, String what) throws InterruptedException {
        check(latch.await(deadline-System.nanoTime(),TimeUnit.NANOSECONDS),what);
    }

    private void expect(String expected) throws InterruptedException {
        String event;
        do {
            event = replies.poll(deadline-System.nanoTime(),TimeUnit.NANOSECONDS);
        } while (!expected.equals(event) && POINTER_ACK.equals(event));
        check(expected.equals(event),"预期 " + expected + "，实际 " + event);
    }

    // Feed the same contact frames to both production recognizers. Place the
    // 1000 x 600 image inside a larger view, offset by (100,80).
    private final DirectTouch direct = new DirectTouch(client::pointer);
    private final LiveMotion swipe = new LiveMotion(client::motion);
    private long t;

    private void touch(int delay, GestureEngine.Action action, float y, float... fingers) {
        t += delay;
        int n = fingers.length;
        float x = fingers[0];
        if (action == DOWN) {
            check(sharing > 0 && client.pointerSupported(),"未获当前显示器确认");
            direct.down(t,t,0,x,y,100,80,1000,600,sharing,false,8,500);
        } else {
            if (action == ADD && n == GestureEngine.SWIPE_FINGERS && direct.blocksSwipe())
                swipe.interrupt(t,"已有触控动作");
            direct.event(action,t,t,n,0,x,y,1,n>1 ? fingers[1] : 0,y);
        }
        float sum = 0;
        for (float value : fingers) sum += value;
        swipe.event(action,t,t,n-1,n,sum/n,y,1200,760);
    }

    private void runContacts() throws InterruptedException {
        touch(10,DOWN,260,350);
        touch(40,UP,260,350);
        await(recovering,"回程中断后未进入恢复");
        await(recovered,"未在原配对内恢复");
        check(relay.refreshed && relay.dropped > 0 && framesInGap >= 3 && sharing == firstEpoch,
                "未确认原通道恢复或丢包期间画面中断");
        check(!replies.contains(POINTER_DONE),"点按未获确认却报告完成");
        System.out.println("PASS   首次点按后丢弃 680 ms 手势回执，共 " + relay.dropped
                + " 包，画面继续接收 " + framesInGap + " 帧，同一配对重新确认");
        touch(10,DOWN,380,850);
        touch(40,UP,380,850);
        expect(POINTER_DONE);
        touch(10,DOWN,200,300);
        touch(40,MOVE,260,500);
        expect(POINTER_ACK);
        touch(40,UP,320,700);
        expect(POINTER_DONE);
        touch(10,DOWN,260,400);
        check(direct.tick(t+=500),"长按未就绪");
        touch(10,MOVE,290,500);
        expect(POINTER_ACK);
        Thread.sleep(600); // Hold still across several heartbeat intervals.
        touch(600,MOVE,350,700);
        touch(40,UP,380,800);
        expect(POINTER_DONE);
        touch(10,DOWN,440,500);
        touch(15,ADD,440,500,700);
        touch(105,MOVE,500,460,660);
        expect(POINTER_ACK);
        touch(30,MOVE,560,420,620);
        touch(10,REMOVE,560,420,620);
        touch(10,UP,560,420);
        expect(POINTER_DONE);
        // Move the first two contacts during settling, then add the third.
        touch(10,DOWN,330,650);
        touch(12,ADD,330,650,750);
        touch(20,MOVE,330,620,720);
        touch(15,ADD,330,620,720,820);
        touch(80,MOVE,330,180,280,380);
        touch(10,REMOVE,330,180,280,380);
        touch(10,REMOVE,330,180,280);
        touch(10,UP,330,180);
        check(swipe.begun==1 && swipe.completed==1 && swipe.cancelled==0,"三指横滑识别次数不符");
        expect(COMPLETED);
        touch(10,DOWN,380,400);
        touch(10,ADD,380,400,600);
        touch(100,MOVE,380,380,620);
        expect(POINTER_ACK);
        touch(40,MOVE,380,350,650);
        touch(5,REMOVE,380,350,650);
        touch(5,UP,380,350);
        expect(POINTER_DONE);
    }

    private void run(String invitation) throws Exception {
        try (ReplyGap link = new ReplyGap(invitation)) {
            relay = link;
            link.start();
            exercise(link.invitation);
            await(link.bye,"未转发断开请求");
        }
    }

    private void exercise(String invitation) throws Exception {
        client.connect(invitation);
        try {
            await(connected,"等待预演批准超时");
            check(client.pointerSupported(),"未协商单指与双指");
            VideoClient video = client.video(this);
            check(video != null,"缺少视频通道");
            video.start();
            await(first,"未收到首屏关键帧");
            runContacts();
            video.switchDisplay();
            await(switched,"未收到新屏关键帧");
            check(sharing == secondEpoch,"新屏代号已失效");
            touch(10,DOWN,380,600);
            touch(40,UP,380,600);
            expect(POINTER_DONE);
            touch(10,DOWN,230,350);
            check(direct.tick(t+=500),"副屏长按未就绪");
            touch(20,MOVE,350,550);
            expect(POINTER_ACK);
        } finally {
            closing = true;
            client.close(); // Deliberate disconnect with drag active. Mac must release it.
            // Don't mask the failed assertion with an already exhausted
            // session deadline during cleanup.
            check(closed.await(1,TimeUnit.SECONDS),"预演尚未退出");
        }
        System.out.println("PASS   视频确认、点按、移动、拖动停留 600 ms、滚动、三指横滑、捏合、跨屏点按与拖动中断开");
    }

    public static void main(String[] args) throws Exception {
        if (args.length != 0) throw new IllegalArgumentException("请通过标准输入提供本机预演邀请");
        try (BufferedReader in = new BufferedReader(new InputStreamReader(System.in, StandardCharsets.US_ASCII))) {
            new PointerClientProbe().run(in.readLine());
        }
    }
}
