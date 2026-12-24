package dev.leo.touchlab;

import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.SocketAddress;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import static dev.leo.touchlab.LiveWire.*;
import static dev.leo.touchlab.LiveClient.BEGIN;
import static dev.leo.touchlab.LiveClient.UPDATE;
import static dev.leo.touchlab.LiveClient.HORIZONTAL;
import static dev.leo.touchlab.LiveClient.VERTICAL;

/** A loopback-only scripted peer. No Android framework or live desktop required. */
public final class LiveClientTest {
    private static final String TEST_KEY = "00112233445566778899aabbccddeeff";
    private static final String PREFIX = "TL1|127.0.0.1|";
    private static void check(boolean condition, String what) {
        if (!condition) throw new AssertionError(what);
    }

    private static void format() throws Exception {
        String valid = PREFIX+"33221|"+TEST_KEY;
        for (String bad : new String[]{"", valid+"1",valid+"|",valid.replace("TL1","TL2"),
                valid.replace("33221","0"),valid.replace("33221","65536"),valid.replace("eeff","fffg")}) {
            try { new Invite(bad); throw new AssertionError("invalid invite"); }
            catch (IllegalArgumentException expected) { }
        }
        for (String host : new String[]{"localhost", "10.0.0", "10.0.0.256", "192.169.0.1", "172.15.1.1",
                "192.168.04.1","0.0.0.0", "8.8.8.8", "224.0.0.1", "169.254.2.3", "::1"}) {
            try { new Invite(valid.replace("127.0.0.1",host)); throw new AssertionError("invalid host"); }
            catch (IllegalArgumentException expected) { }
        }
        for (String host : new String[]{"192.168.3.4","172.16.0.1","172.31.0.9","10.0.1.2"})
            new Invite(valid.replace("127.0.0.1",host));
        LiveWire wire = new LiveWire(new Invite(valid));
        Frame frame = new Frame(ACTIVE,HORIZONTAL,false,9,10,11,12,-54321);
        byte[] packet = wire.seal(frame);
        check(packet.length==68 && !Arrays.equals(packet,wire.seal(frame)),"packet size / nonce");
        check(wire.open(packet,67)==null && wire.open(packet,69)==null,"reject truncated and oversized datagrams");
        byte[] wrong = packet.clone();
        wrong[20] ^= 1;
        check(wire.open(wrong,68)==null,"reject invalid authentication tag");
        Frame decoded = wire.open(packet,68);
        check(decoded.type==ACTIVE && decoded.axis==HORIZONTAL && decoded.position==-54321 && decoded.client==9
                && decoded.seq==10 && decoded.ack==11 && decoded.stroke==12 && !decoded.live,"GCM roundtrip");
        check(wire.open(wire.seal(new Frame(ACTIVE,1,false,9,10,11,12,Integer.MIN_VALUE)),68)==null,
                "invalid position");
        Pointer zoom = Pointer.sample(5,9,.25f,.6f,8f,0);
        Frame pointer = new Frame(POINTER_ACTIVE,5,true,9,10,11,12,0,zoom);
        byte[] full = wire.seal(pointer);
        check(full.length == 88 && !Arrays.equals(full,wire.seal(pointer)),"pointer size and nonce");
        Frame decodedPointer = wire.open(full,full.length);
        check(decodedPointer.type==POINTER_ACTIVE && decodedPointer.axis==5 && decodedPointer.live
                && decodedPointer.pointer.epoch==9 && decodedPointer.pointer.x==25000
                && decodedPointer.pointer.y==60000 && decodedPointer.pointer.u==800000,"pointer extension");
        full[61] ^= 1;
        check(wire.open(full,full.length)==null && wire.open(full,68)==null,"extension authentication");
        check(wire.open(wire.seal(new Frame(POINTER_ACTIVE,1,false,9,10,11,12,0)),68)==null,
                "missing extension");
        check(wire.open(wire.seal(new Frame(ACTIVE,1,false,9,10,11,12,0,zoom)),88)==null,
                "unexpected extension");
        check(Pointer.sample(1,1,0,0,0,1)==null && Pointer.sample(3,1,1,0,Float.NaN,1)==null
                && Pointer.sample(4,1,1,1,-1,1)!=null && Pointer.sample(4,1,1,1,-1.001f,1)==null
                && Pointer.sample(5,1,1,1,.125f,0)!=null && Pointer.sample(5,1,1,1,8.001f,0)==null
                && Pointer.sample(5,1,1,1,.124f,0)==null && Pointer.sample(5,1,1,1,1,1)==null,
                "pointer bounds");
    }

    private static final class Peer implements AutoCloseable {
        final DatagramSocket socket;
        final LiveWire wire;
        final LiveClient client;
        final LinkedBlockingQueue<String> states = new LinkedBlockingQueue<>();
        final AtomicInteger terminals = new AtomicInteger();
        volatile float refreshReason, recoveryResult;
        final AtomicInteger pointerTerminals = new AtomicInteger(), recovering = new AtomicInteger(), recovered = new AtomicInteger();
        long sent, previous, clientId;
        SocketAddress target;
        final int videoPort;

        Peer() throws Exception { this(0); }
        Peer(int localVideoPort) throws Exception { this(localVideoPort,false); }
        Peer(int localVideoPort,boolean relay443) throws Exception { this(localVideoPort,relay443,false); }
        Peer(int localVideoPort,boolean relay443,boolean product) throws Exception {
            InetAddress host = InetAddress.getByAddress(new byte[]{127,0,0,1});
            socket = new DatagramSocket(new InetSocketAddress(host,0));
            socket.setSoTimeout(1800);
            int advertised=65535;
            while (advertised==socket.getLocalPort() || advertised==localVideoPort) advertised--;
            videoPort=advertised;
            String invite = PREFIX + socket.getLocalPort() + "|" + TEST_KEY;
            wire = new LiveWire(new Invite(invite));
            client = new LiveClient((state,info,rtt,live,p) -> {
                check(!info.contains(TEST_KEY),"pairing leaked");
                if (LiveClient.RECOVERING.equals(info) || LiveClient.RECOVERED.equals(info)) {
                    check(state==LiveClient.CONNECTED,"recovery retains pairing");
                    if (LiveClient.RECOVERING.equals(info)) refreshReason=p;
                    else recoveryResult=p;
                    (LiveClient.RECOVERING.equals(info) ? recovering : recovered).incrementAndGet();
                } else if (state == LiveClient.CONNECTED) check(rtt >= 0 && rtt <= (localVideoPort==0 ? 450 : 2000),"RTT");
                if (info.equals(LiveClient.COMPLETED) || info.equals(LiveClient.RETRACTED)) terminals.incrementAndGet();
                if (info.equals(LiveClient.POINTER_DONE) || info.equals(LiveClient.POINTER_CANCELLED)) pointerTerminals.incrementAndGet();
                states.offer(state==LiveClient.CLOSED ? "closed" : info);
            },localVideoPort,relay443);
            if (product) client.enableProduct();
            client.connect(invite);
        }

        public void close() {
            client.close();
            socket.close();
        }

        void expect(String info) throws Exception {
            while (true) {
                String event = states.poll(2,TimeUnit.SECONDS);
                if (info.equals(event)) return;
                check(event != null && !"closed".equals(event),"expected state " + info + ", got " + event);
            }
        }

        Frame receive() throws Exception {
            DatagramPacket packet = new DatagramPacket(new byte[POINTER_SIZE+1],POINTER_SIZE+1);
            socket.receive(packet);
            check(target==null || target.equals(packet.getSocketAddress()),"recovery changed UDP endpoint");
            target = packet.getSocketAddress();
            Frame frame = wire.open(packet.getData(),packet.getLength());
            check(frame != null && frame.seq > previous && (!frame.live || frame.pointer!=null),"packet order");
            previous = frame.seq;
            if (clientId == 0) clientId = frame.client;
            check(clientId==frame.client,"stable peer");
            return frame;
        }

        Frame next(int type) throws Exception {
            Frame f = receive();
            for (int i=0; f.type != type && i<32; i++) {
                check(f.type == ACTIVE || f.type == IDLE || f.type==POINTER_ACTIVE,
                        "wanted " + type + " got " + f.type);
                f = receive();
            }
            check(f.type == type,"unexpected packet type");
            return f;
        }

        void send(Frame f) throws Exception {
            byte[] data = wire.seal(f);
            socket.send(new DatagramPacket(data,data.length,target));
        }

        Frame reply(Frame f, int type) throws Exception {
            Frame reply = new Frame(type,f.pointer==null ? f.axis : 0,f.live,f.client,++sent,f.seq,f.stroke,
                    f.type == HELLO ? 0 : f.position);
            send(reply);
            return reply;
        }

        void pair(boolean wait) throws Exception {
            Frame hello = next(HELLO);
            check(hello.ack == 0 && hello.position == 2,"initial ack and pointer capability");
            if (wait) {
                send(new Frame(READY,0,false,hello.client ^ 1,++sent,hello.seq,0,0));
                send(new Frame(READY,0,false,hello.client,++sent,hello.seq+1,0,0));
                reply(hello,WAIT);
                expect("请在 Mac 上确认本次连接");
                client.motion(BEGIN,HORIZONTAL,0);
                client.motion(END,HORIZONTAL,1f);
                hello = receive();
                check(hello.type == HELLO,"gesture blocked before explicit approval");
            }
            Frame ready = reply(hello,READY);
            Frame idle = next(IDLE);
            check(idle.ack == ready.seq,"acknowledge approved session");
            reply(idle,ECHO);
            expect("Mac 预演");
        }

        void pairPointers() throws Exception {
            Frame hello = next(HELLO);
            check(hello.position==2 && !client.pointerSupported(),"no pointer before approval");
            send(new Frame(READY,2,false,hello.client,++sent,hello.seq,0,videoPort));
            expect("Mac 预演");
            check(client.pointerSupported(),"pointer approval");
            reply(next(IDLE),ECHO);
            expect("Mac 预演");
            check(!client.recovering() && client.acceptsDown(0),"initial down allowed");
        }

        void recovering(Frame hello, int capability) throws Exception {
            check(hello.type==HELLO && hello.position==capability && hello.axis==0 && hello.stroke==0,
                    "repeat initial capability on original connection");
            expect(LiveClient.RECOVERING);
            check(client.recovering() && !client.acceptsDown(0) && recovered.get()==0,
                    "new touches blocked until fresh idle echo");
        }

        Frame ready(Frame hello, int axis, int port, boolean live) throws Exception {
            Frame ready = new Frame(READY,axis,live,clientId,++sent,hello.seq,0,port);
            send(ready);
            Frame idle = receive();
            check(idle.type==IDLE && idle.ack==ready.seq && idle.stroke==0,"recovery needs fresh idle");
            check(client.recovering() && !client.acceptsDown(0),"READY alone cannot authorize input");
            return idle;
        }

        void recover(Frame idle, boolean live) throws Exception {
            Frame echo = new Frame(ECHO,0,live,clientId,++sent,idle.seq,0,0);
            send(echo);
            expect(LiveClient.RECOVERED);
            send(echo); // Neither a second recovery nor another touch.
            Thread.sleep(5);
            check(!client.recovering() && client.acceptsDown(0) && !client.acceptsDown(2000),
                    "only a new down after recovery");
            check(recovering.get()==1 && recovered.get()==1,"one pair of recovery transitions");
            String report = client.connectionReport();
            check(report.contains("连接后 ") && report.contains("距上次手势回执 ")
                    && report.contains("空闲心跳补发 ") && !report.contains(TEST_KEY)
                    && !report.contains("127.0.0.1"),
                    "non-sensitive connection diagnostics");
        }
    }

    private static void capabilities() throws Exception {
        try (Peer p = new Peer()) {
            Frame first = p.next(HELLO);
            check(first.position == 2 && p.client.video(null) == null,"no video before approval");
            p.send(new Frame(READY,0,false,first.client,++p.sent,first.seq,0,-1));
            p.send(new Frame(READY,0,false,first.client,++p.sent,first.seq,0,65536));
            p.send(new Frame(READY,0,false,first.client,++p.sent,first.seq,0,p.socket.getLocalPort()));
            p.send(new Frame(READY,2,false,first.client,++p.sent,first.seq,0,0));
            check(p.next(HELLO).position == 2,"invalid video port ignored");
            Frame fallback = p.next(HELLO);
            check(fallback.position == 1,"video fallback");
            p.send(new Frame(READY,2,false,fallback.client,++p.sent,fallback.seq,0,1234));
            check(p.next(HELLO).position == 1,"no pointer upgrade on video HELLO");
            Frame old = p.next(HELLO);
            check(old.position == 0,"legacy host fallback");
            p.reply(old,WAIT);
            p.expect("请在 Mac 上确认本次连接");
            Frame repeat = p.next(HELLO);
            check(repeat.position == 0 && p.client.video(null)==null,"legacy waiting");
            p.reply(repeat,READY);
            p.expect("Mac 预演");
            check(p.client.video(null)==null && !p.client.pointerSupported(),"gesture-only host");
            p.reply(p.next(IDLE),ECHO);
            Frame legacy = p.next(HELLO);
            p.recovering(legacy,0);
            p.recover(p.ready(legacy,0,0,false),false);
            check(!p.client.pointerSupported() && p.client.video(null)==null,"preserve legacy capability");
        }
        try (Peer p = new Peer()) {
            Frame hello = p.next(HELLO);
            int port = p.socket.getLocalPort() == 65535 ? 65534 : 65535;
            p.send(new Frame(READY,0,false,hello.client,++p.sent,hello.seq,0,port));
            p.expect("Mac 预演");
            p.reply(hello,WAIT);
            check(p.client.video(null)!=null && p.client.video(null)==null && !p.client.pointerSupported(),
                    "one subscription on a video-only host");
            p.client.close();
            check(p.client.video(null)==null,"no video after close");
        }
    }

    private static void pointerTransport() throws Exception {
        try (Peer p = new Peer()) {
            p.pairPointers();
            p.client.pointer(1,3,2,true,.2f,.3f,.2f,.3f); // Wrong mode.
            p.client.pointer(1,3,2,false,.2f,.3f,.3f,.4f); // Tap cannot move.
            p.client.pointer(1,3,2,false,.2f,.3f,.2f,.3f);
            Frame tap = p.receive();
            check(tap.type==POINTER_END && tap.stroke==1 && tap.axis==1 && !tap.live && tap.pointer.x==20000
                    && tap.pointer.y==30000 && tap.pointer.epoch==2,"one-shot tap");
            // A pointer ack has no axis. A stale or malformed ack cannot consume the stroke.
            p.send(new Frame(FINISHED,1,false,tap.client,++p.sent,tap.seq,tap.stroke,0));
            Frame retry = p.receive();
            check(retry.type==POINTER_END && retry.stroke==tap.stroke && retry.pointer.x==tap.pointer.x,
                    "lost tap retried with same stroke");
            Frame done = p.reply(retry,FINISHED);
            p.send(done);
            p.expect(LiveClient.POINTER_DONE);

            check(!p.client.connectionReport().contains("进度回执"),"tap retries must not count as progress");
            check(p.client.connectionReport().contains("三指发送 · 进度变化 0 次，重复保活 0 次。"),
                    "tap retries are not swipe packets");
            p.client.pointer(3,1,2,false,.25f,.30f,.3f,.35f);
            Frame drag = p.next(POINTER_ACTIVE);
            check(drag.axis==3 && drag.stroke==2 && drag.pointer.x==25000 && drag.pointer.u==30000,"drag start");
            Frame hold = p.next(POINTER_ACTIVE);
            check(hold.stroke==drag.stroke && hold.pointer.v==35000,"stationary drag heartbeat");
            p.reply(hold,ECHO);
            p.expect(LiveClient.POINTER_ACK);
            p.client.pointer(3,2,2,false,.25f,.30f,.5f,.6f);
            p.client.pointer(3,3,2,false,.25f,.30f,.7f,.8f);
            Frame end = p.next(POINTER_END);
            check(end.stroke==2 && end.pointer.x==25000 && end.pointer.y==30000
                    && end.pointer.u==70000 && end.pointer.v==80000,"drag endpoint");
            p.reply(end,FINISHED);
            p.expect(LiveClient.POINTER_DONE);

            // Even a quick first-and-last update needs an active echo.
            p.client.pointer(4,1,2,false,.5f,.5f,0,-.1f);
            p.client.pointer(4,3,2,false,.5f,.5f,.25f,-.4f);
            Frame scroll = p.next(POINTER_ACTIVE);
            Frame scrollRetry = p.next(POINTER_ACTIVE);
            check(scroll.stroke==3 && scrollRetry.pointer.u==25000 && scrollRetry.pointer.v==-40000,
                    "coalesced scroll is cumulative");
            p.reply(scrollRetry,ECHO);
            p.reply(p.next(POINTER_END),FINISHED);
            p.expect(LiveClient.POINTER_DONE);
            p.client.pointer(5,1,2,false,.2f,.9f,1.25f,0);
            Frame pinch = p.next(POINTER_ACTIVE);
            check(pinch.stroke==4 && pinch.pointer.u==125000,"pinch");
            p.client.pointer(5,4,2,false,.2f,.9f,1.25f,0);
            p.reply(p.next(POINTER_CANCEL),FINISHED);
            p.expect(LiveClient.POINTER_CANCELLED);

            p.client.motion(BEGIN,HORIZONTAL,0);
            p.client.motion(UPDATE,HORIZONTAL,.6f);
            Frame swipe = p.next(ACTIVE);
            check(swipe.stroke==5 && swipe.pointer==null,"three fingers share stroke order");
            p.reply(swipe,ECHO);
            p.client.motion(END,HORIZONTAL,.6f);
            p.reply(p.next(END),FINISHED);
            p.expect(LiveClient.COMPLETED);
            check(p.terminals.get()==1,"pointer events do not alter three-finger counts");
            String progress=p.client.connectionReport();
            check(progress.contains("拖动进度回执 1 次") && progress.contains("双指滚动进度回执 1 次")
                    && progress.contains("三指进度回执 1 次"),"keep gesture progress RTT by type");
        }
    }

    private static void pointerSafety() throws Exception {
        try (Peer p = new Peer()) {
            p.pairPointers();
            synchronized (p.client) {
                p.client.pointer(3,1,1,false,.1f,.1f,.3f,.4f);
                p.client.pointer(3,4,1,false,.1f,.1f,.3f,.4f);
                p.client.pointer(1,3,1,false,.1f,.1f,.1f,.1f);
                p.client.cancelPointers();
            }
            p.client.pointer(3,1,2,false,.25f,.25f,.45f,.45f);
            Frame drag = p.receive();
            check(drag.stroke==3 && drag.type==POINTER_ACTIVE,"rotation discarded unsent tap and drag");
            p.client.cancelPointers();
            Frame release = p.next(POINTER_CANCEL);
            check(release.stroke==drag.stroke,"rotation releases sent drag without waiting for echo");
            p.reply(release,FINISHED);
            p.expect(LiveClient.POINTER_CANCELLED);

            p.client.pointer(1,3,1,false,.5f,.5f,.5f,.5f); // Previous display.
            p.client.pointer(2,1,2,false,.1f,.2f,.3f,.4f);
            Frame move = p.next(POINTER_ACTIVE);
            check(move.stroke==4 && move.axis==2,"stale epoch ignored");
            p.client.pointer(2,3,2,false,.1f,.2f,.3f,.4f);
            p.client.pointer(1,3,2,false,.4f,.4f,.4f,.4f);
            p.client.motion(BEGIN,HORIZONTAL,0);
            p.client.motion(END,HORIZONTAL,.8f);
            p.send(new Frame(ABORT,0,true,move.client,++p.sent,move.seq,move.stroke,0));
            p.expect(LiveClient.POINTER_ABORTED);
            check(p.client.connectionReport().contains("模式变更 1 次"),"queued swipe lost to a mode change");
            p.client.pointer(1,3,2,false,.2f,.2f,.2f,.2f);
            p.client.pointer(1,3,2,true,.8f,.8f,.8f,.8f);
            Frame tap = p.receive();
            if (tap.type==IDLE) tap = p.receive();
            check(tap.type==POINTER_END && tap.stroke==7 && tap.live && tap.pointer.x==80000,
                    "old pointer and three-finger commands cleared on mode change");
            p.reply(tap,FINISHED);
            p.expect(LiveClient.POINTER_DONE);
            p.client.pointer(3,1,2,true,.25f,.25f,.45f,.45f);
            p.reply(p.next(POINTER_ACTIVE),ECHO);
            p.expect(LiveClient.POINTER_ACK);
            p.client.close();
            p.next(BYE);
            p.expect("closed");
            check(!p.client.pointerSupported(),"disconnect revoked capability");
        }
    }

    private static void pointerQueue() throws Exception {
        try (Peer p = new Peer()) {
            p.pairPointers();
            synchronized (p.client) {
                p.client.pointer(1,3,2,false,.2f,.2f,.2f,.2f);
                Thread.sleep(175); // Hold dispatch beyond the maximum age of an unsent action.
                p.client.pointer(1,3,2,false,.7f,.7f,.7f,.7f);
            }
            Frame fresh = p.next(POINTER_END);
            check(fresh.stroke==2 && fresh.pointer.x==70000,"unsent stale tap discarded");
            p.reply(fresh,FINISHED);
            p.expect(LiveClient.POINTER_DONE);
            synchronized (p.client) {
                p.client.pointer(3,1,2,false,.1f,.2f,.3f,.4f);
                p.client.pointer(3,4,2,false,.1f,.2f,.3f,.4f);
                p.client.motion(BEGIN,HORIZONTAL,0);
            }
            Frame swipe = p.receive();
            check(swipe.type==ACTIVE && swipe.stroke==4,"no press on unsent cancellation");
            p.reply(swipe,ECHO);
            p.client.motion(CANCEL,HORIZONTAL,0);
            p.reply(p.next(CANCEL),FINISHED);
            p.expect(LiveClient.RETRACTED);
        }
    }

    private static void loss() throws Exception {
        try (Peer p = new Peer()) {
            p.pair(true);
            p.client.motion(BEGIN,HORIZONTAL,0);
            p.client.motion(UPDATE,HORIZONTAL,-.73f);
            p.client.motion(END,HORIZONTAL,-.73f);
            // Drop first ACTIVE. Terminal must wait until an active is acknowledged.
            Frame a = p.next(ACTIVE), b = p.next(ACTIVE);
            check(a.stroke == 1 && b.stroke == 1 && b.position == -73000,"active recovery");
            p.reply(b,ECHO);
            p.expect(LiveClient.ACTIVE_ACK);
            Frame end = p.next(END);
            check(end.stroke == 1 && end.position == -73000,"terminal position");
            // New gesture should queue behind the pending END.
            p.client.motion(BEGIN,VERTICAL,0);
            p.client.motion(UPDATE,VERTICAL,.6f);
            Frame retry = p.receive();
            check(retry.type==END && retry.stroke==1 && retry.position == end.position,"lost terminal retried");
            Frame finished = p.reply(retry,FINISHED);
            p.send(finished);
            p.expect(LiveClient.COMPLETED);
            Frame next = p.next(ACTIVE);
            check(next.axis==VERTICAL && next.stroke==2 && next.position==60000,"queued gesture preserved");
            p.reply(next,ECHO);
            p.send(finished);
            // A stationary contact must keep the server watchdog alive.
            for (int n=0; n<3; n++) {
                Frame hold = p.next(ACTIVE);
                check(hold.position==60000 && hold.stroke==2,"hold heartbeat");
                p.reply(hold,ECHO);
            }
            p.client.motion(UPDATE,VERTICAL,0);
            p.client.motion(CANCEL,VERTICAL,0);
            Frame cancel = p.next(CANCEL);
            check(cancel.stroke==2 && cancel.position==0,"pullback cancellation");
            p.reply(cancel,FINISHED);
            p.expect(LiveClient.RETRACTED);
            check(p.terminals.get()==2,"duplicate ignored");
            p.client.close();
            p.next(BYE);
            p.expect("closed");
        }
    }

    private static void abortAndStop() throws Exception {
        try (Peer p = new Peer()) {
            p.pair(false);
            p.client.motion(BEGIN,HORIZONTAL,0);
            for (int i=1; i<=800; i++) p.client.motion(UPDATE,HORIZONTAL,i/1000f);
            Frame f = p.next(ACTIVE);
            int packets = 1;
            while (f.position != 80000 && packets < 20) { f = p.next(ACTIVE); packets++; }
            check(f.position==80000 && packets<20,"coalesced updates");
            p.reply(f,ABORT);
            p.expect(LiveClient.ABORTED);
            p.client.motion(END,HORIZONTAL,.8f);
            Frame idle = p.next(IDLE);
            p.reply(idle,ECHO);
            p.client.motion(BEGIN,HORIZONTAL,0);
            p.client.motion(UPDATE,HORIZONTAL,.81f);
            Frame fresh = p.next(ACTIVE);
            check(fresh.stroke==2,"fresh begin after abort");
            p.reply(fresh,ECHO);
            p.client.motion(END,HORIZONTAL,.49f);
            Frame shortStroke = p.next(CANCEL);
            p.reply(shortStroke,FINISHED);
            p.expect(LiveClient.RETRACTED);
            Frame pause = p.next(IDLE);
            p.reply(pause,GOODBYE);
            p.expect("closed");
        }
    }

    // Wait behind the tap, then spend two network round trips on a flick that
    // was already released. Only a reply to an existing END may cross 300 ms.
    private static void queuedTerminal(int tapMs, int activeMs, int endMs, boolean deliver) throws Exception {
        queuedTerminal(tapMs,activeMs,endMs,deliver,false);
    }

    private static void queuedTerminal(int tapMs,int activeMs,int endMs,boolean deliver,boolean relay443) throws Exception {
        try (DatagramSocket video=new DatagramSocket(new InetSocketAddress("127.0.0.1",0));
             Peer p=new Peer(relay443 ? video.getLocalPort() : 0,relay443)) {
            p.pairPointers();
            p.client.pointer(1,LiveClient.POINTER_FINISH,2,false,.2f,.3f,.2f,.3f);
            Frame tap = p.receive();
            check(tap.type==POINTER_END && tap.axis==1 && tap.stroke==1,"first tap");
            p.client.motion(BEGIN,HORIZONTAL,0);
            p.client.motion(END,HORIZONTAL,-.75f);
            long released = System.nanoTime();
            Thread.sleep(tapMs);
            p.reply(tap,FINISHED);
            p.expect(LiveClient.POINTER_DONE);
            Frame active;
            while ((active=p.receive()).type==POINTER_END)
                check(active.stroke==tap.stroke && active.axis==1,"only retry the first tap");
            check(active.type==ACTIVE && active.stroke==2 && active.position==-75000,"queued flick");
            Thread.sleep(activeMs);
            p.reply(active,ECHO);
            p.expect(LiveClient.ACTIVE_ACK);
            Frame end = p.next(END);
            long firstEnd = System.nanoTime();
            check(end.stroke==active.stroke && end.position==active.position
                    && firstEnd-released<300_000_000L,"flick END sent inside the action window");

            // Read retries as they arrive so buffered packets are not mistaken
            // for new sends after the deadline. No other action may follow.
            long deadline = firstEnd+TimeUnit.MILLISECONDS.toNanos(endMs);
            while (System.nanoTime()<deadline) {
                p.socket.setSoTimeout((int)Math.max(1,(deadline-System.nanoTime())/1_000_000L));
                Frame retry;
                try { retry = p.receive(); }
                catch (java.net.SocketTimeoutException waiting) { continue; }
                long elapsed = TimeUnit.NANOSECONDS.toMillis(System.nanoTime()-released);
                check(retry.type==END && retry.stroke==end.stroke && retry.position==end.position
                        && elapsed<300,"unexpected packet "+retry.type+" at "+elapsed+" ms after release");
            }
            p.socket.setSoTimeout(1800);
            check(System.nanoTime()-released>=300_000_000L && p.recovering.get()==0 && !p.client.recovering(),
                    "await in-flight END confirmation without recovery");
            if (deliver) {
                Frame done = p.reply(end,FINISHED);
                p.send(done);
                p.expect(LiveClient.COMPLETED);
                Frame idle = p.receive();
                check(idle.type==IDLE && idle.ack==done.seq && p.terminals.get()==1 && p.pointerTerminals.get()==1
                        && p.recovering.get()==0 && p.client.acceptsDown(0),"one completion, no replay or recovery");
                p.reply(idle,ECHO);
            } else {
                Frame hello = p.receive();
                long elapsed = TimeUnit.NANOSECONDS.toMillis(System.nanoTime()-firstEnd);
                check(elapsed>=135 && elapsed<205,"bounded wait from first END, got "+elapsed+" ms");
                p.recovering(hello,2);
                p.reply(end,FINISHED); // Arrives after recovery started.
                p.recover(p.ready(hello,2,p.videoPort,false),false);
                check(p.terminals.get()==0 && p.pointerTerminals.get()==1,"ignore obsolete END confirmation");
            }
        }
    }

    private static void lostTerminal() throws Exception {
        try (Peer p = new Peer()) {
            p.pairPointers();
            p.client.pointer(1,3,2,false,.2f,.3f,.2f,.3f);
            Frame tap = p.receive();
            check(tap.type==POINTER_END,"tap before outage");
            p.client.pointer(3,1,2,false,.1f,.1f,.2f,.2f);
            p.client.pointer(3,3,2,false,.1f,.1f,.5f,.5f);
            p.client.motion(BEGIN,HORIZONTAL,0);
            p.client.motion(END,HORIZONTAL,.8f);
            int repeats = 0;
            Frame f;
            while ((f=p.receive()).type!=HELLO) {
                check(f.type==POINTER_END && f.stroke==tap.stroke && f.pointer.x==tap.pointer.x
                        && ++repeats<20,"only retry the same tap before terminal timeout");
            }
            check(repeats>0,"terminal retry");
            p.recovering(f,2);
            Frame stale = p.reply(tap,FINISHED);
            p.send(stale);
            p.client.pointer(1,3,2,false,.15f,.15f,.15f,.15f);
            p.client.motion(BEGIN,VERTICAL,0);
            p.client.motion(END,VERTICAL,-.9f);
            Frame idle = p.ready(f,2,p.videoPort,false);
            p.client.pointer(3,1,2,false,.2f,.1f,.5f,.4f);
            p.recover(idle,false);
            // A late finger lift cannot end a stroke discarded during recovery.
            p.client.pointer(3,3,2,false,.2f,.1f,.6f,.5f);
            p.client.motion(END,HORIZONTAL,1f);
            p.client.pointer(1,3,2,false,.8f,.8f,.8f,.8f);
            Frame next = p.receive();
            check(next.type==POINTER_END && next.axis==1 && next.stroke>tap.stroke
                    && next.pointer.x==80000,"queued drag, tap and swipe discarded");
            p.reply(next,FINISHED);
            p.expect(LiveClient.POINTER_DONE);
            check(p.pointerTerminals.get()==1 && p.terminals.get()==0,"no synthetic or duplicate completion");
        }
    }

    private static void confirmedTap(Peer p, int stroke, float x) throws Exception {
        p.client.pointer(1,LiveClient.POINTER_FINISH,2,false,x,.5f,x,.5f);
        // A retry can already be in flight when the delayed ECHO arrives.
        Frame tap = p.next(POINTER_END);
        check(tap.stroke==stroke && tap.axis==1 && tap.ack==p.sent && tap.pointer.x==Math.round(x*SCALE),
                "fresh tap on the original connection, using the latest confirmation");
        p.reply(tap,FINISHED);
        p.expect(LiveClient.POINTER_DONE);
        check(p.pointerTerminals.get()==stroke,"each point tap completed exactly once");
    }

    private static void shortIdleLoss(int lost, boolean afterTap) throws Exception {
        String path = (afterTap ? "after tap" : "after pairing") + ", lost idle replies=" + lost;
        try (Peer p = new Peer()) {
            p.pairPointers();
            if (afterTap) confirmedTap(p,1,.25f);
            // Ignore one or two consecutive heartbeat requests, then delay
            // the next real reply. Never answer a recovery HELLO in this test.
            for (int i=0; i<=lost; i++) {
                Frame idle = p.receive();
                check(idle.type==IDLE && idle.stroke==0 && idle.ack==p.sent,
                        path + ": expected an idle retry, got " + idle.type);
                if (i==lost) {
                    Thread.sleep(45);
                    p.reply(idle,ECHO);
                }
            }
            String event = p.states.poll(1,TimeUnit.SECONDS);
            check("Mac 预演".equals(event) && p.client.acceptsDown(0) && !p.client.recovering(),
                    path + ": expected uninterrupted preview, got " + event);
            confirmedTap(p,afterTap ? 2 : 1,.75f);
            check(p.recovering.get()==0 && p.recovered.get()==0 && p.client.pointerSupported(),
                    path + ": a short heartbeat loss must not trigger recovery");
        }
    }

    // Model a stable, lossless 210 ms RTT, including the Mac's independent
    // 450 ms response age check. Keep all probes in flight instead of blocking
    // the fake peer on one sleep and accidentally delaying the next reply.
    private static void sustainedIdleRtt() throws Exception {
        final long oneWay = 105;
        try (Peer p = new Peer()) {
            Frame hello = p.next(HELLO);
            long start = TimeUnit.NANOSECONDS.toMillis(System.nanoTime());
            ArrayList<Long> macSent = new ArrayList<>();
            macSent.add(0L);  // Server sequence numbers begin at 1.
            macSent.add(start-oneWay);
            p.send(new Frame(READY,2,false,hello.client,++p.sent,hello.seq,0,p.videoPort));
            p.expect("Mac 预演");

            ArrayDeque<Frame> pending = new ArrayDeque<>();
            boolean tapped = false;
            int tapsInFlight = 0, heartbeats = 0, expired = 0;
            while (true) {
                long now = TimeUnit.NANOSECONDS.toMillis(System.nanoTime());
                check(now-start<2000,"no tap confirmation at 210 ms RTT");
                check(!p.client.recovering() && p.recovering.get()==0,
                        "false recovery after "+(now-start)+" ms on a lossless 210 ms link, stale="+expired);
                long due = pending.isEmpty() ? now+20 : macSent.get((int)p.sent+1)+oneWay;
                if (now>=due) {
                    Frame f = pending.removeFirst();
                    p.reply(f,f.type==IDLE ? ECHO : FINISHED);
                    if (f.type==IDLE) heartbeats++;
                    else tapsInFlight--;
                    continue;
                }
                if (!tapped && now-start>=900) {
                    check(heartbeats>=3 && p.client.acceptsDown(0),"sustained idle without reset");
                    p.client.pointer(1,LiveClient.POINTER_FINISH,2,false,.75f,.5f,.75f,.5f);
                    tapped = true;
                }
                if (tapped && p.pointerTerminals.get()>0 && tapsInFlight==0) break;

                p.socket.setSoTimeout((int)Math.min(20,due-now));
                Frame f;
                try { f = p.receive(); }
                catch (java.net.SocketTimeoutException waiting) { continue; }
                long arrival = TimeUnit.NANOSECONDS.toMillis(System.nanoTime())+oneWay;
                check(f.type!=HELLO,"false recovery HELLO after "+(arrival-oneWay-start)
                        +" ms at 210 ms RTT, stale="+expired);
                check(f.type==IDLE || (tapped && f.type==POINTER_END && f.axis==1
                        && f.stroke==1 && f.pointer.x==75000 && f.pointer.y==50000),
                        "only idle probes and one distinct tap");
                check(f.ack>0 && f.ack<=p.sent,"reference an actual response");
                if (arrival-macSent.get((int)f.ack)>450) {
                    expired++; // Same rejection as the Mac, no simulated packet loss.
                    continue;
                }
                if (f.type==POINTER_END) tapsInFlight++;
                pending.addLast(f);
                macSent.add(arrival); // Mac acknowledges immediately on receipt.
            }
            p.expect(LiveClient.POINTER_DONE);
            check(p.pointerTerminals.get()==1 && p.recovering.get()==0 && p.recovered.get()==0,
                    "one tap confirmed without reconnecting");
        }
    }

    private static Frame latestIdle(Peer p,boolean allowHello) throws Exception {
        for (int i=0;i<64;i++) {
            Frame f=p.receive();
            if (allowHello && f.type==HELLO && f.position==2) continue;
            check(f.type==IDLE && f.stroke==0,"no command or capability fallback on a slow link");
            if (f.ack==p.sent) return f;
        }
        throw new AssertionError("no heartbeat for the latest response");
    }

    private static void productPause(int phase) throws Exception {
        try (Peer p = new Peer(32011,true,true)) {
            Frame hello = p.next(HELLO);
            check(hello.position==3,"product handshake");
            p.send(new Frame(READY,3,true,p.clientId,++p.sent,hello.seq,0,p.videoPort));
            p.expect("Mac 实测");
            Frame idle = p.next(IDLE);
            p.send(new Frame(ECHO,0,true,p.clientId,++p.sent,idle.seq,0,0));
            p.expect("Mac 实测");
            p.client.target(5,true);
            long revision = p.client.inputRevision();
            boolean release = phase==END;
            Frame pending;
            if (phase==IDLE) pending = p.next(IDLE);
            else {
                p.client.motion(BEGIN,HORIZONTAL,0);
                p.client.motion(UPDATE,HORIZONTAL,.8f);
                pending = p.next(ACTIVE);
                p.send(new Frame(ECHO,pending.axis,true,p.clientId,++p.sent,pending.seq,pending.stroke,pending.position));
                p.expect(LiveClient.ACTIVE_ACK);
            }
            if (release) {
                p.client.motion(END,HORIZONTAL,.8f);
                pending = p.next(END);
                p.client.pointer(1,3,5,true,.5f,.5f,.5f,.5f);
            }
            long start = System.nanoTime();
            Frame probe;
            do {
                probe = p.receive();
                check(probe.type==IDLE || probe.type==phase,"only original stroke before pause");
            } while (probe.type!=IDLE || !p.client.inputPaused());
            check(System.nanoTime()-start < 450_000_000L,"fresh IDLE before the control lease expires");
            check(p.client.inputPaused() && !p.client.canControl(5) && !p.client.acceptsDown(0)
                    && !p.client.recovering(),"short pause, same target");
            check(p.client.takeUnknownRelease()==release && !p.client.takeUnknownRelease(),"unknown release warning once");
            p.send(new Frame(release ? FINISHED : ECHO,pending.axis,true,p.clientId,++p.sent,
                    pending.seq,pending.stroke,pending.position));
            Frame retry = p.receive();
            check(retry.type==IDLE && retry.ack==probe.ack && p.client.inputPaused(),"late reply cannot rearm input");
            p.send(new Frame(ECHO,0,true,p.clientId,++p.sent,probe.seq,0,0));
            Frame confirm = latestIdle(p,false);
            check(p.client.inputPaused() && !p.client.canControl(5) && !p.client.acceptsDown(0)
                    && p.client.inputRevision()==revision,"first IDLE only advances the acknowledgement");
            p.client.pointer(1,3,5,true,.4f,.5f,.4f,.5f);
            p.send(new Frame(ECHO,0,true,p.clientId,++p.sent,retry.seq,0,0));
            Frame repeat = p.receive();
            check(repeat.type==IDLE && repeat.ack==confirm.ack && p.client.inputPaused()
                    && p.states.isEmpty(),"queued earlier IDLE cannot count as confirmation");
            p.send(new Frame(ECHO,0,true,p.clientId,++p.sent,confirm.seq,0,0));
            p.expect("Mac 实测");
            Thread.sleep(5);
            check(p.client.canControl(5) && !p.client.canControl(6) && p.client.acceptsDown(0)
                    && !p.client.acceptsDown(500) && p.client.inputRevision()!=revision
                    && p.recovering.get()==0 && p.terminals.get()==0,"new DOWN only, no HELLO or synthetic success");
            p.client.motion(END,HORIZONTAL,.8f);
            p.client.pointer(1,3,5,true,.7f,.5f,.7f,.5f);
            Frame tap = p.next(POINTER_END);
            check(tap.pointer.x==70000 && tap.pointer.epoch==5,"queued tap and old UP discarded");
            p.client.target(0,false);
            check(p.client.takeUnknownRelease() && !p.client.takeUnknownRelease(),
                    "host hold reports a sent unconfirmed tap exactly once");
            idle = p.next(IDLE);
            p.send(new Frame(ECHO,0,true,p.clientId,++p.sent,idle.seq,0,0));
            p.expect("Mac 实测");
            check(!p.client.canControl(5),"host hold cannot be lifted by UDP");
            p.client.target(5,true);
            Thread.sleep(5);
            check(p.client.canControl(5) && p.client.acceptsDown(0) && !p.client.acceptsDown(100),
                    "held=false requires a new physical DOWN on the same epoch");
        }
    }

    private static void meshDelay() throws Exception {
        try (DatagramSocket video=new DatagramSocket(new InetSocketAddress("127.0.0.1",0));
             Peer p=new Peer(video.getLocalPort())) {
            Frame hello=p.receive();
            Thread.sleep(800);
            p.reply(hello,WAIT);
            p.expect("请在 Mac 上确认本次连接");
            for (int i=0;i<3;i++) {
                hello=p.receive();
                check(hello.type==HELLO && hello.position==2,"keep pointer and video during delayed approval");
            }
            Thread.sleep(1200);
            p.send(new Frame(READY,2,false,p.clientId,++p.sent,hello.seq,0,p.videoPort));
            p.expect("Mac 预演");
            check(p.client.pointerSupported() && p.client.video(null)!=null,"slow approval keeps video");
            for (int delay : new int[]{800,1200}) {
                Frame idle=latestIdle(p,delay==800);
                check(!p.client.acceptsDown(0) && p.client.inputPaused(),"slow echo does not grant input");
                p.client.pointer(3,1,2,false,.1f,.1f,.3f,.3f);
                p.client.motion(BEGIN,HORIZONTAL,0);
                Thread.sleep(delay);
                p.reply(idle,ECHO);
                p.expect("Mac 预演");
            }
            check(p.recovering.get()==0 && p.client.connectionReport().contains("正常心跳回执 2 次"),
                    "slow idle replies neither cause a refresh nor drop the link");
            p.reply(latestIdle(p,false),ECHO);
            p.expect("Mac 预演");
            Thread.sleep(5);
            check(p.client.acceptsDown(0) && !p.client.acceptsDown(1000),"fresh touches only");
            confirmedTap(p,1,.5f);
            p.client.pointer(3,1,2,false,.1f,.1f,.3f,.3f);
            Frame drag=p.next(POINTER_ACTIVE);
            long start=System.nanoTime();
            hello=p.next(HELLO);
            check(System.nanoTime()-start<600_000_000L,"mesh must not extend drag freshness");
            p.recovering(hello,2);
            Thread.sleep(800);
            p.reply(drag,ECHO);
            p.send(new Frame(READY,2,false,p.clientId,++p.sent,hello.seq,0,p.videoPort));
            Frame idle=latestIdle(p,true);
            Thread.sleep(800);
            p.reply(idle,ECHO);
            p.expect(LiveClient.RECOVERED);
            check(!p.client.confirmDrag() && !p.client.acceptsDown(0),"late replies cannot restore a drag");
            p.reply(latestIdle(p,false),ECHO);
            p.expect("Mac 预演");
            Thread.sleep(5);
            check(p.client.acceptsDown(0) && !p.client.confirmDrag(),"old drag retired permanently");
        }
    }

    // Count retries as they arrive, rather than draining buffered datagrams
    // after the simulated delay. The passive window must send nothing.
    private static Frame relayWait(Peer p, Frame end, int delayMs) throws Exception {
        return relayWait(p,end,delayMs,null);
    }

    private static Frame relayWait(Peer p, Frame end, int delayMs, Frame progress) throws Exception {
        long start=System.nanoTime(), until=start+TimeUnit.MILLISECONDS.toNanos(delayMs);
        int retries=0;
        Frame last=end;
        try {
            while (System.nanoTime()<until) {
                p.socket.setSoTimeout((int)Math.max(1,(until-System.nanoTime())/1_000_000L));
                try { last=p.receive(); }
                catch (java.net.SocketTimeoutException waiting) { continue; }
                long age=(System.nanoTime()-start)/1_000_000L;
                check(last.type==end.type && last.stroke==end.stroke && last.position==end.position
                        && age<300,"unexpected relay send "+last.type+" after "+age+" ms");
                retries++;
                if (progress!=null && age>=175) {
                    // Keep the old input lease fresh across the 450 ms boundary.
                    p.reply(progress,ECHO);
                    p.expect(LiveClient.ACTIVE_ACK);
                    progress=null;
                }
            }
        } finally { p.socket.setSoTimeout(1800); }
        check(progress==null && retries>=1 && retries<=6 && !p.client.recovering(),"bounded relay terminal retries "+retries);
        return last;
    }

    private static void heldSwipeTiming() {
        long sent=0;
        int retries=0;
        while (true) {
            long wake=LiveClient.heldSwipeWake(sent,0);
            if (wake==330) break;
            check(wake<330 && wake-sent>=25 && wake-sent<=40,"bounded ACTIVE repeats");
            if (wake<100) check(wake-sent==40,"healthy cadence unchanged");
            sent=wake;
            retries++;
        }
        // Eleven opportunities before the same cutoff, versus eight at 40 ms.
        check(retries==11 && sent==305,"no burst or repeat at the 330 ms deadline");
        check(LiveClient.heldSwipeWake(155,154)==195,"new echo disarms the early repeat");
        check(LiveClient.heldSwipeWake(322,0)==330,"wake for cancellation before another send");
        check(LiveClient.idleRetryMs(false,330)==45 && LiveClient.idleRetryMs(true,330)==25
                && LiveClient.idleRetryMs(true,1999)==25 && LiveClient.idleRetryMs(true,2000)==45,
                "accelerate only the bounded post-pause IDLE handshake");
    }

    // Hold a fixed position and discard the first eight ACTIVE repeats.
    // Previously the ninth was due at 360 ms, after the lease had expired.
    private static void relayHeldSwipe(boolean outage) throws Exception {
        try (DatagramSocket video=new DatagramSocket(new InetSocketAddress("127.0.0.1",0));
             Peer p=new Peer(video.getLocalPort(),true)) {
            p.pairPointers();
            p.client.motion(BEGIN,HORIZONTAL,0);
            p.client.motion(UPDATE,HORIZONTAL,.82f);
            Frame first=p.next(ACTIVE);
            if (first.position==0) first=p.next(ACTIVE);
            check(first.position==82000,"initial position");
            p.reply(first,ECHO);
            p.expect(LiveClient.ACTIVE_ACK);
            Frame repeat=first;
            for (int i=0;i<9;i++) {
                repeat=p.receive();
                check(repeat.type==ACTIVE && repeat.stroke==first.stroke && repeat.axis==first.axis
                        && repeat.position==first.position,"only fresh ACTIVE for the same held stroke");
            }
            String report=p.client.connectionReport();
            check(report.contains("输入资格 · 当前有效 1，距上次有效输入回执 ")
                    && report.contains("三指保活 · 主动补发 ") && !report.contains("主动补发 0 次")
                    && report.contains("按住时超时 0 次"),"count only transmitted probes");
            check(report.contains("三指发送 · 进度变化 1 次，重复保活 ") && !report.contains("重复保活 0 次"),
                    "repeated active packets do not inflate progress changes");
            if (!outage) {
                p.reply(repeat,ECHO);
                p.expect(LiveClient.ACTIVE_ACK);
                p.client.motion(END,HORIZONTAL,.82f);
                Frame end=p.next(END);
                check(end.stroke==first.stroke,"no new stroke after short interruption");
                Frame done=p.reply(end,FINISHED);
                p.expect(LiveClient.COMPLETED);
                p.send(done);
                p.next(IDLE);
                check(p.terminals.get()==1 && p.recovering.get()==0,"exactly one confirmed swipe");
                return;
            }
            Frame hello=p.next(HELLO);
            p.recovering(hello,2);
            report=p.client.connectionReport();
            check(report.contains("输入资格 · 当前有效 0，")
                    && report.contains("按住时超时 1 次，最近超时输入回执年龄 ")
                    && !report.contains("最近超时输入回执年龄 0 毫秒")
                    && !report.contains("发送最长间隔 0 毫秒"),"preserve the interruption snapshot");
            p.reply(repeat,ECHO);
            p.recover(p.ready(hello,2,p.videoPort,false),false);
            p.client.motion(UPDATE,HORIZONTAL,.85f);
            p.client.motion(END,HORIZONTAL,.85f);
            check(p.receive().type==IDLE && p.terminals.get()==0
                    && p.client.connectionReport().contains("按住时超时 1 次"),
                    "late progress cannot restore or release a retired swipe");
        }
    }

    private static void relayJitter(boolean recover) throws Exception {
        try (DatagramSocket video=new DatagramSocket(new InetSocketAddress("127.0.0.1",0));
             Peer p=new Peer(video.getLocalPort(),true)) {
            p.pairPointers();
            Frame first=p.next(IDLE), late=p.next(IDLE);
            p.client.motion(BEGIN,HORIZONTAL,0);
            p.client.motion(UPDATE,HORIZONTAL,-.8f);
            Frame active=p.next(ACTIVE);
            Thread.sleep(130);
            long goodAt=System.nanoTime();
            p.reply(first,ECHO);
            p.expect("Mac 预演");
            Thread.sleep(225);
            // Both echoes are now 355 ms old. The previous echo arrived
            // only 225 ms ago and has about 105 ms left, even after this batch.
            p.reply(late,ECHO);
            p.expect("Mac 预演");
            p.reply(active,ECHO);
            p.expect(LiveClient.ACTIVE_ACK);
            check(!p.client.inputPaused() && !p.client.recovering()
                    && p.client.connectionReport().contains("心跳 1 次，进度 1 次"),
                    "late echoes must not prematurely stop a swipe");
            p.client.motion(END,HORIZONTAL,-.8f);
            if (recover) {
                p.next(HELLO); // also rejects any END authorized by the slow ACTIVE alone
                long age=(System.nanoTime()-goodAt)/1_000_000L;
                check(age>=325 && age<490 && p.client.inputPaused() && p.client.recovering(),
                        "late echoes extended or shortened the original deadline: "+age);
            } else {
                Frame timely=null;
                for (int i=0;i<4;i++) timely=p.next(ACTIVE);
                p.reply(timely,ECHO);
                p.expect(LiveClient.ACTIVE_ACK);
                Frame end=p.next(END);
                check(end.stroke==active.stroke,"ongoing swipe retained");
                p.reply(end,FINISHED);
                p.expect(LiveClient.COMPLETED);
                check(p.recovering.get()==0 && p.terminals.get()==1,"exactly one swipe completion");
            }
        }
    }

    private static void relayDelayedSwipe(boolean cancel) throws Exception {
        try (DatagramSocket video=new DatagramSocket(new InetSocketAddress("127.0.0.1",0));
             Peer p=new Peer(video.getLocalPort(),true)) {
            p.pairPointers();
            p.client.motion(BEGIN,HORIZONTAL,0);
            p.client.motion(UPDATE,HORIZONTAL,-.8f);
            Frame active=p.next(ACTIVE);
            p.reply(active,ECHO);
            p.expect(LiveClient.ACTIVE_ACK);
            p.client.motion(cancel ? CANCEL : END,HORIZONTAL,-.8f);
            Frame end=p.next(cancel ? CANCEL : END);
            Frame last=relayWait(p,end,366);
            check(p.client.inputPaused() && !p.client.acceptsDown(0),"expired input during passive wait");
            p.client.motion(BEGIN,VERTICAL,0);
            p.client.pointer(1,LiveClient.POINTER_FINISH,2,false,.1f,.1f,.1f,.1f);
            p.reply(active,ECHO);
            p.reply(active,FINISHED);
            p.send(new Frame(FINISHED,end.axis,false,p.clientId,++p.sent,end.seq,end.stroke,end.position+1));
            p.send(new Frame(FINISHED,end.axis,true,p.clientId,++p.sent,end.seq,end.stroke,end.position));
            Thread.sleep(12);
            check(p.terminals.get()==0 && p.client.inputPaused() && !p.client.recovering(),
                    "only the matching terminal can settle a late release");
            Frame done=p.reply(last,FINISHED);
            p.expect(cancel ? LiveClient.RETRACTED : LiveClient.COMPLETED);
            p.send(done);
            Frame idle=p.receive();
            check(idle.type==IDLE && idle.ack==done.seq && p.client.inputPaused() && !p.client.acceptsDown(0),
                    "a late receipt alone cannot authorize input");
            p.reply(idle,ECHO);
            p.expect("Mac 预演");
            Thread.sleep(5);
            check(p.client.acceptsDown(0) && !p.client.acceptsDown(1000) && p.terminals.get()==1
                    && p.client.connectionReport().contains("停发后收到 1 次，超时 0 次"),"fresh DOWN required");
            p.client.pointer(1,LiveClient.POINTER_FINISH,2,false,.7f,.5f,.7f,.5f);
            Frame fresh=p.next(POINTER_END);
            check(fresh.stroke==2 && fresh.pointer.x==70000,"no replay after passive wait");
            p.reply(fresh,FINISHED);
            p.expect(LiveClient.POINTER_DONE);
            check(p.pointerTerminals.get()==1 && p.terminals.get()==1 && p.recovering.get()==0,
                    "next input succeeded exactly once");
        }
    }

    private static void relayMovePause(boolean released,boolean silence) throws Exception {
        try (DatagramSocket video=new DatagramSocket(new InetSocketAddress("127.0.0.1",0));
             Peer p=new Peer(video.getLocalPort(),true)) {
            p.pairPointers();
            long good=System.nanoTime();
            Frame oldIdle=p.next(IDLE);
            p.client.pointer(DirectTouch.MOVE,LiveClient.POINTER_BEGIN,2,false,.1f,.2f,.3f,.4f);
            Frame move=p.next(POINTER_ACTIVE);
            if (released) p.client.pointer(DirectTouch.MOVE,LiveClient.POINTER_FINISH,2,false,.1f,.2f,.4f,.5f);
            Frame probe=p.next(IDLE);
            long age=(System.nanoTime()-good)/1_000_000L;
            check(age>=310 && age<450 && p.client.inputPaused() && !p.client.acceptsDown(0),
                    "stop a lone MOVE at its original input deadline: "+age);
            check(p.client.connectionReport().contains("单指移动 · "+(released ? "尚未发出终点" : "手势中")
                    +" · 移动停发，等待新心跳"),"record exact motion and phase");
            // Even a still-young IDLE sent before retirement is insufficient.
            p.reply(oldIdle,ECHO);
            p.reply(move,ECHO);
            Thread.sleep(10);
            check(p.client.inputPaused() && !p.client.acceptsDown(0) && p.states.isEmpty(),
                    "pre-pause echoes must not restore input");
            p.client.pointer(DirectTouch.TAP,LiveClient.POINTER_FINISH,2,false,.5f,.6f,.5f,.6f);
            p.client.motion(BEGIN,HORIZONTAL,0);
            p.client.motion(END,HORIZONTAL,.8f);
            if (silence) {
                Frame hello=p.receive();
                while (hello.type==IDLE && System.nanoTime()-good<2_500_000_000L) hello=p.receive();
                check(System.nanoTime()-good<2_500_000_000L,"MOVE probes do not extend the mesh deadline");
                p.recovering(hello,2);
                p.reply(probe,ECHO);
                p.recover(p.ready(hello,2,p.videoPort,false),false);
                check(p.client.connectionReport().contains("停发 1 次，新心跳确认 0 次"),
                        "full recovery was required after prolonged silence");
                return;
            }
            if (released) {
                Thread.sleep(345);
                p.reply(probe,ECHO);
                Thread.sleep(10);
                check(p.client.inputPaused() && p.states.isEmpty(),"slow post-pause IDLE cannot renew input");
                // Skip the probes that accumulated during the delay.
                for (int i=0;i<4;i++) {
                    probe=p.receive();
                    check(probe.type==IDLE,"send only IDLE while the move is retired");
                }
            }
            p.send(new Frame(ECHO,0,released,p.clientId,++p.sent,probe.seq,0,0));
            p.expect(released ? "Mac 实测" : "Mac 预演");
            Thread.sleep(5);
            check(p.recovering.get()==0 && p.client.acceptsDown(0) && !p.client.acceptsDown(300)
                    && p.client.connectionReport().contains("停发 1 次，新心跳确认 1 次"),
                    "single round trip, new DOWN required");
            p.client.pointer(DirectTouch.MOVE,LiveClient.POINTER_UPDATE,2,released,.1f,.2f,.6f,.7f);
            p.client.pointer(DirectTouch.MOVE,LiveClient.POINTER_FINISH,2,released,.1f,.2f,.6f,.7f);
            p.client.pointer(DirectTouch.MOVE,LiveClient.POINTER_BEGIN,2,released,.7f,.8f,.9f,.9f);
            Frame fresh=p.receive();
            while (fresh.type==IDLE) fresh=p.receive();
            check(fresh.type==POINTER_ACTIVE && fresh.stroke==2 && fresh.pointer.x==70000
                    && fresh.live==released && p.pointerTerminals.get()==0,"no old operation after a fresh IDLE");
        }
    }

    private static void relayMoveBoundary(boolean sentEnd,boolean secondMove) throws Exception {
        try (DatagramSocket video=new DatagramSocket(new InetSocketAddress("127.0.0.1",0));
             Peer p=new Peer(video.getLocalPort(),true)) {
            p.pairPointers();
            p.client.pointer(DirectTouch.MOVE,LiveClient.POINTER_BEGIN,2,false,.1f,.2f,.3f,.4f);
            Frame move=p.next(POINTER_ACTIVE);
            p.reply(move,ECHO);
            p.expect(LiveClient.POINTER_ACK);
            if (sentEnd) {
                // Make END young enough to be converted to CANCEL on blur.
                Thread.sleep(145);
                p.client.pointer(DirectTouch.MOVE,LiveClient.POINTER_FINISH,2,false,.1f,.2f,.5f,.6f);
                Frame end=p.next(POINTER_END);
                synchronized (p.client) {
                    Thread.sleep(210);
                    p.client.cancelPointers();
                }
                Frame hello=p.receive();
                while (hello.type==POINTER_END && hello.stroke==end.stroke) hello=p.receive();
                p.recovering(hello,2);
                check(p.client.connectionReport().contains("原终点已发，取消未发")
                        && p.client.connectionReport().contains("停发 0 次，新心跳确认 0 次"),
                        "converting a written END cannot bypass full recovery");
                p.reply(end,FINISHED);
                p.recover(p.ready(hello,2,p.videoPort,false),false);
                check(p.pointerTerminals.get()==0,"no completion after terminal conversion");
                return;
            }
            // Let foreground cancellation win the lock as the input lease
            // expires, before the worker can write a terminal or start HELLO.
            synchronized (p.client) {
                if (secondMove) {
                    p.client.pointer(DirectTouch.MOVE,LiveClient.POINTER_FINISH,2,false,.1f,.2f,.5f,.6f);
                    p.client.pointer(DirectTouch.MOVE,LiveClient.POINTER_BEGIN,2,false,.6f,.7f,.8f,.9f);
                }
                Thread.sleep(350);
                if (!secondMove) p.client.cancelPointers();
            }
            Frame probe=p.next(IDLE);
            String report=p.client.connectionReport();
            check(report.contains(secondMove ? "队列 2 笔 · 抬手" : "队列 1 笔 · 取消")
                    && report.contains("同屏纯移动，未发过终点") && p.client.inputPaused(),
                    "retire only unsent MOVE terminals at the boundary");
            p.reply(move,FINISHED);
            p.reply(probe,ECHO);
            p.expect("Mac 预演");
            Thread.sleep(5);
            check(!p.client.acceptsDown(500) && p.client.acceptsDown(0)
                    && p.pointerTerminals.get()==0 && p.recovering.get()==0 && p.receive().type==IDLE,
                    "no movement, cancellation or replay after a fresh heartbeat");
        }
    }

    private static void relayMoveMixedQueue() throws Exception {
        try (DatagramSocket video=new DatagramSocket(new InetSocketAddress("127.0.0.1",0));
             Peer p=new Peer(video.getLocalPort(),true)) {
            p.pairPointers();
            p.client.pointer(DirectTouch.MOVE,LiveClient.POINTER_BEGIN,2,false,.1f,.2f,.3f,.4f);
            p.next(POINTER_ACTIVE);
            p.client.pointer(DirectTouch.MOVE,LiveClient.POINTER_FINISH,2,false,.1f,.2f,.4f,.5f);
            p.client.pointer(DirectTouch.TAP,LiveClient.POINTER_FINISH,2,false,.5f,.6f,.5f,.6f);
            Frame hello=p.next(HELLO);
            p.recovering(hello,2);
            p.recover(p.ready(hello,2,p.videoPort,false),false);
            check(p.client.connectionReport().contains("停发 0 次，新心跳确认 0 次")
                    && p.client.connectionReport().contains("混合操作") && p.receive().type==IDLE,
                    "queued tap still requires full recovery and never replays");
        }
    }

    private static void relayMoveHandoff(boolean liftEarly,boolean keepMoving) throws Exception {
        try (DatagramSocket video=new DatagramSocket(new InetSocketAddress("127.0.0.1",0));
             Peer p=new Peer(video.getLocalPort(),true)) {
            p.pairPointers();
            p.client.pointer(DirectTouch.MOVE,LiveClient.POINTER_BEGIN,2,false,.1f,.2f,.3f,.4f);
            Frame move=p.next(POINTER_ACTIVE);
            p.reply(move,ECHO);
            p.expect(LiveClient.POINTER_ACK);
            p.client.pointer(DirectTouch.MOVE,LiveClient.POINTER_INTERRUPT,2,false,.1f,.2f,.3f,.4f);
            Frame cancel=p.next(POINTER_CANCEL);
            p.client.motion(BEGIN,HORIZONTAL,0);
            p.client.motion(UPDATE,HORIZONTAL,.55f);
            if (liftEarly) p.client.motion(END,HORIZONTAL,.55f);
            relayWait(p,cancel,220);
            p.reply(cancel,FINISHED);
            p.expect(LiveClient.POINTER_CANCELLED);
            Frame idle=p.receive();
            check(idle.type==IDLE,"old swipe sample cannot start after MOVE cancellation");
            p.reply(idle,ECHO);
            p.expect("Mac 预演");
            if (!keepMoving) {
                if (!liftEarly) p.client.motion(END,HORIZONTAL,.75f);
                check(p.receive().type==IDLE,"UP alone never starts a stale swipe");
                check(p.client.connectionReport().contains("排队过期 1 次")
                        && p.client.connectionReport().contains("收到 1 次，入队 1 次，终点首发 0 次"),
                        "expired unsent END accounted once");
                return;
            }
            p.client.motion(UPDATE,HORIZONTAL,.8f);
            Frame swipe=p.next(ACTIVE);
            check(swipe.stroke==2 && swipe.position==80000,"only current post-cancel movement may start");
            p.reply(swipe,ECHO);
            p.expect(LiveClient.ACTIVE_ACK);
            p.client.motion(END,HORIZONTAL,.85f);
            Frame end=p.next(END);
            check(end.position==85000 && end.stroke==swipe.stroke,"correct swipe release");
            Frame duplicate=p.reply(end,FINISHED);
            p.send(duplicate);
            p.expect(LiveClient.COMPLETED);
            check(p.client.connectionReport().contains("收到 1 次，入队 1 次，终点首发 1 次，完成 1 次，中止 0 次，已发未确认 0 次"),
                    "one complete swipe despite repeated terminal packets");
        }
    }

    private static void relayUnsentSwipe() throws Exception {
        try (DatagramSocket video=new DatagramSocket(new InetSocketAddress("127.0.0.1",0));
             Peer p=new Peer(video.getLocalPort(),true)) {
            p.pairPointers();
            p.client.motion(BEGIN,HORIZONTAL,0);
            p.client.motion(END,HORIZONTAL,.75f);
            p.reply(p.next(ACTIVE),ABORT);
            p.expect(LiveClient.ABORTED);
            check(p.client.connectionReport().contains("进度中止 1 次"),"progress abort before first END counted");
            p.client.motion(BEGIN,HORIZONTAL,0);
            p.reply(p.next(ACTIVE),ECHO);
            p.expect(LiveClient.ACTIVE_ACK);
            p.client.motion(END,HORIZONTAL,.8f);
            p.reply(p.next(END),ABORT);
            p.expect(LiveClient.ABORTED);
            check(p.client.connectionReport().contains("收到 2 次，入队 2 次，终点首发 1 次，完成 0 次，中止 1 次，已发未确认 0 次"),
                    "Mac terminal abort accounted separately from rejected progress");
        }
    }

    private static void relayLateSwipe(boolean cancel,boolean lost) throws Exception {
        try (DatagramSocket video=new DatagramSocket(new InetSocketAddress("127.0.0.1",0));
             Peer p=new Peer(video.getLocalPort(),true)) {
            p.pairPointers();
            p.client.motion(BEGIN,HORIZONTAL,0);
            p.client.motion(UPDATE,HORIZONTAL,-.8f);
            Frame active=p.next(ACTIVE);
            p.reply(active,ECHO);
            p.expect(LiveClient.ACTIVE_ACK);
            p.client.motion(cancel ? CANCEL : END,HORIZONTAL,-.8f);
            Frame end=p.next(cancel ? CANCEL : END);
            long start=System.nanoTime();
            p.client.pointer(1,LiveClient.POINTER_FINISH,2,false,.3f,.5f,.3f,.5f);
            Frame retry=relayWait(p,end,485,cancel ? active : null);
            check(p.client.inputPaused() && !p.client.acceptsDown(0),"receipt-only interval forbids input");
            p.client.motion(BEGIN,VERTICAL,0);
            p.client.pointer(1,LiveClient.POINTER_FINISH,2,false,.5f,.5f,.5f,.5f);
            p.reply(active,FINISHED);
            p.reply(retry,ECHO);
            p.send(new Frame(FINISHED,end.axis,true,p.clientId,++p.sent,retry.seq,end.stroke,end.position));
            p.send(new Frame(FINISHED,end.axis,false,p.clientId,++p.sent,retry.seq,end.stroke,end.position+1));
            p.send(new Frame(FINISHED,end.axis,false,p.clientId,++p.sent,retry.seq,end.stroke+1,end.position));
            Thread.sleep(12);
            check(p.terminals.get()==0 && p.client.inputPaused() && !p.client.recovering(),
                    "wrong mode, progress, stroke or position cannot settle a swipe");
            if (lost) {
                Frame hello=p.receive();
                long elapsed=(System.nanoTime()-start)/1_000_000L;
                check(elapsed>=785 && elapsed<938,"loss timeout must be relative to first swipe terminal: "+elapsed);
                p.recovering(hello,2);
                p.reply(retry,FINISHED);
                p.recover(p.ready(hello,2,p.videoPort,true),true);
                check(p.terminals.get()==0 && p.client.connectionReport().contains("终点首发后 800 毫秒未确认")
                        && p.client.connectionReport().contains("已发未确认 1 次")
                        && p.client.connectionReport().contains("超过 450 毫秒后确认 0 次"),
                        "no completion after recovery or mode switch");
                return;
            }
            // Exercise both late original packets and a short-RTT retry that
            // arrived beyond the absolute input cutoff.
            Frame result=p.reply(cancel ? retry : end,FINISHED);
            p.expect(cancel ? LiveClient.RETRACTED : LiveClient.COMPLETED);
            p.send(result);
            p.reply(retry,FINISHED);
            Frame idle=p.receive();
            check(idle.type==IDLE && idle.ack==result.seq && p.client.inputPaused()
                    && !p.client.acceptsDown(0),"late result cannot authorize the queue");
            p.reply(idle,ECHO);
            p.expect("Mac 预演");
            Thread.sleep(5);
            check(p.client.acceptsDown(0) && !p.client.acceptsDown(500)
                    && p.terminals.get()==1 && p.recovering.get()==0
                    && p.client.connectionReport().contains("超过 450 毫秒后确认 1 次"),
                    "exactly one result and only a new DOWN after fresh IDLE");
            p.client.pointer(1,LiveClient.POINTER_FINISH,2,false,.7f,.5f,.7f,.5f);
            Frame fresh=p.next(POINTER_END);
            check(fresh.pointer.x==70000 && fresh.stroke==3,"queued inputs never replayed");
        }
    }

    private static void queryReleasedSwipe(int outcome, boolean changeMode) throws Exception {
        try (DatagramSocket video=new DatagramSocket(new InetSocketAddress("127.0.0.1",0));
             Peer p=new Peer(video.getLocalPort(),true)) {
            p.pairPointers();
            p.client.motion(BEGIN,HORIZONTAL,0);
            p.client.motion(UPDATE,HORIZONTAL,.82f);
            p.reply(p.next(ACTIVE),ECHO);
            p.expect(LiveClient.ACTIVE_ACK);
            p.client.motion(END,HORIZONTAL,.82f);
            Frame end=p.next(END);
            relayWait(p,end,700); // lose every release receipt, not the pairing
            Frame hello=p.receive();
            p.recovering(hello,2);
            check(hello.ack==(QUERY_END | end.stroke) && p.refreshReason==LiveClient.UNKNOWN_REFRESH,
                    "only an already sent END gets a read-only query");
            p.send(new Frame(READY_FINISHED,2,false,p.clientId,++p.sent,hello.seq,end.stroke+1,p.videoPort));
            p.send(new Frame(READY_FINISHED,2,false,p.clientId,++p.sent,end.seq,end.stroke,p.videoPort));
            p.send(new Frame(READY_FINISHED,2,false,p.clientId,++p.sent,hello.seq,end.stroke,p.videoPort-1));
            Frame retry=p.receive();
            check(retry.type==HELLO && retry.ack==hello.ack,"ignore mismatched query replies");
            Frame receipt=new Frame(outcome,2,changeMode && outcome==READY_SEALED,p.clientId,++p.sent,retry.seq,end.stroke,p.videoPort);
            p.send(receipt);
            Frame idle=p.receive();
            check(idle.type==IDLE && idle.ack==receipt.seq && !p.client.acceptsDown(0)
                    && p.client.connectionReport().contains("已发未确认 1 次"),"cannot skip the new idle round trip");
            p.send(receipt);
            p.recover(idle,changeMode);
            p.send(receipt);
            boolean done=!changeMode && outcome==READY_FINISHED;
            float expected=changeMode ? 0 : done ? LiveClient.RESOLVED_END : LiveClient.SEALED_END;
            String counts=changeMode ? "完成 0 次，中止 0 次，未确认 1 次" :
                    done ? "完成 1 次，中止 0 次，未确认 0 次" : "完成 0 次，中止 1 次，未确认 0 次";
            check(p.recoveryResult==expected && p.terminals.get()==0 && p.client.connectionReport()
                    .contains("三指结果查询 · 发起 1 次，"+counts),"single result, no synthetic gesture");
            check(p.receive().type==IDLE,"never replay the retired swipe");
        }
    }

    private static void relayLostTerminal() throws Exception {
        try (DatagramSocket video=new DatagramSocket(new InetSocketAddress("127.0.0.1",0));
             Peer p=new Peer(video.getLocalPort(),true)) {
            p.pairPointers();
            p.client.pointer(1,LiveClient.POINTER_FINISH,2,false,.2f,.2f,.2f,.2f);
            Frame tap=p.next(POINTER_END);
            long began=System.nanoTime();
            Frame retry=relayWait(p,tap,370);
            Frame hello=p.receive();
            long elapsed=(System.nanoTime()-began)/1_000_000L;
            check(elapsed>=425 && elapsed<560,"first write bounds the relay receipt window: "+elapsed);
            p.recovering(hello,2);
            p.reply(retry,FINISHED);
            p.recover(p.ready(hello,2,p.videoPort,false),false);
            check(p.pointerTerminals.get()==0 && p.client.connectionReport().contains("停发后收到 0 次，超时 1 次"),
                    "missing receipt and late retry are not success");
        }
    }

    private static void relayRotation() throws Exception {
        try (DatagramSocket video=new DatagramSocket(new InetSocketAddress("127.0.0.1",0));
             Peer p=new Peer(video.getLocalPort(),true)) {
            p.pairPointers();
            p.client.pointer(3,LiveClient.POINTER_BEGIN,2,false,.2f,.3f,.2f,.3f);
            Frame drag=p.next(POINTER_ACTIVE);
            p.reply(drag,ECHO);
            p.expect(LiveClient.POINTER_ACK);
            p.client.pointer(3,LiveClient.POINTER_FINISH,2,false,.2f,.3f,.6f,.7f);
            Frame end=p.next(POINTER_END);
            long started=System.nanoTime();
            relayWait(p,end,170);
            // A delayed progress echo keeps the lease fresh, isolating the
            // separate deadline for sending a release after rotation.
            p.reply(drag,ECHO);
            p.expect(LiveClient.POINTER_ACK);
            p.client.cancelPointers();
            Frame cancel=p.receive();
            check(cancel.type==POINTER_CANCEL && cancel.stroke==end.stroke,"rotation retracts in-flight UP");
            while (System.nanoTime()-started<380_000_000L) {
                p.socket.setSoTimeout(20);
                Frame retry;
                try { retry=p.receive(); }
                catch (java.net.SocketTimeoutException waiting) { continue; }
                check(retry.type==POINTER_CANCEL && retry.stroke==end.stroke
                        && System.nanoTime()-started<300_000_000L,"rotation extended original send deadline");
            }
            p.socket.setSoTimeout(1800);
            p.reply(end,FINISHED);
            p.reply(cancel,FINISHED);
            p.expect(LiveClient.POINTER_CANCELLED);
            check(p.pointerTerminals.get()==1 && !p.client.confirmDrag(),"old release ignored after rotation");
        }
    }

    private static void relayDragSafety(boolean release) throws Exception {
        try (DatagramSocket video=new DatagramSocket(new InetSocketAddress("127.0.0.1",0));
             Peer p=new Peer(video.getLocalPort(),true)) {
            p.pairPointers();
            p.client.pointer(3,LiveClient.POINTER_BEGIN,2,false,.2f,.3f,.2f,.3f);
            Frame drag=p.next(POINTER_ACTIVE);
            if (!release) {
                long began=System.nanoTime();
                Frame hello=p.next(HELLO);
                check(System.nanoTime()-began<425_000_000L,"no extra delay on a held drag");
                p.recovering(hello,2);
                p.reply(drag,ECHO);
                p.recover(p.ready(hello,2,p.videoPort,false),false);
                check(!p.client.confirmDrag() && p.pointerTerminals.get()==0,"lost drag not restored");
                return;
            }
            p.reply(drag,ECHO);
            p.expect(LiveClient.POINTER_ACK);
            p.client.pointer(3,LiveClient.POINTER_FINISH,2,false,.2f,.3f,.6f,.7f);
            Frame end=p.next(POINTER_END);
            // A queued tap behind a stale release must not be replayed.
            p.client.pointer(1,LiveClient.POINTER_FINISH,2,false,.3f,.5f,.3f,.5f);
            relayWait(p,end,368);
            p.reply(end,ABORT);
            p.expect(LiveClient.POINTER_ABORTED);
            Frame idle=p.receive();
            check(idle.type==IDLE && !p.client.confirmDrag() && p.pointerTerminals.get()==0 && p.client.inputPaused(),
                    "late ABORT retires drag and queue without fake completion");
            p.reply(idle,ECHO);
            p.expect("Mac 预演");
            Thread.sleep(5);
            check(p.client.acceptsDown(0) && !p.client.confirmDrag(),"new input only after fresh idle");
        }
    }

    private static void meshVideo() throws Exception {
        try (DatagramSocket video=new DatagramSocket(new InetSocketAddress("127.0.0.1",0));
             Peer p=new Peer(video.getLocalPort())) {
            p.pairPointers();
            VideoClient subscribed=p.client.video(new VideoClient.Listener() {
                public void onFrame(byte[] data,boolean key,int width,int height,int epoch,int number,int sent) {}
                public void onStatus(int state,int display,int count,int epoch) {}
            });
            check(subscribed!=null,"mesh approval opens a video subscription");
            subscribed.start();
            video.setSoTimeout(1500);
            DatagramPacket packet=new DatagramPacket(new byte[128],128);
            video.receive(packet);
            check(packet.getLength()==68,"video feedback reaches the local mesh port");
            Frame hello=p.receive();
            while (hello.type==IDLE) hello=p.receive();
            p.recovering(hello,2);
            p.send(new Frame(READY,2,false,p.clientId,++p.sent,hello.seq,0,video.getLocalPort()));
            Frame retry=p.receive();
            check(retry.type==HELLO && p.client.recovering(),"local video port must not replace the Mac READY port");
            p.recover(p.ready(retry,2,p.videoPort,false),false);
        }
    }

    private static void heartbeatRecovery() throws Exception {
        try (Peer p = new Peer()) {
            p.pairPointers();
            Frame previousIdle = p.next(IDLE);
            Frame hello = p.next(HELLO); // Drop successive idle replies.
            p.recovering(hello,2);
            p.reply(previousIdle,ECHO);
            p.send(new Frame(READY,2,false,p.clientId,++p.sent,1,0,p.videoPort)); // Initial HELLO.
            p.send(new Frame(READY,2,false,p.clientId,++p.sent,hello.seq,0,p.videoPort-1));
            p.send(new Frame(READY,0,false,p.clientId,++p.sent,hello.seq,0,p.videoPort));
            p.send(new Frame(READY,2,false,p.clientId,++p.sent,hello.seq+100,0,p.videoPort));
            Frame retry = p.receive();
            check(retry.type==HELLO && retry.position==2 && p.client.recovering(),
                    "old, future, wrong port and downgraded READY must not unlock");
            Frame idle = p.ready(retry,2,p.videoPort,true);
            p.reply(previousIdle,ECHO);
            p.send(new Frame(ECHO,0,true,p.clientId,++p.sent,retry.seq,0,0));
            p.send(new Frame(ECHO,0,true,p.clientId,++p.sent,idle.seq,0,1));
            p.send(new Frame(ECHO,1,true,p.clientId,++p.sent,idle.seq,0,0));
            p.send(new Frame(ECHO,0,true,p.clientId,++p.sent,idle.seq,1,0));
            Thread.sleep(20);
            check(p.client.recovering() && p.recovered.get()==0,"stale and malformed ECHO blocked");
            p.recover(idle,true);
            p.client.pointer(1,3,2,false,.2f,.2f,.2f,.2f); // Old mode.
            p.client.pointer(1,3,2,true,.7f,.7f,.7f,.7f);
            Frame tap = p.receive();
            if (tap.type==IDLE) tap = p.receive(); // A mode change schedules an immediate heartbeat.
            check(tap.type==POINTER_END && tap.live && tap.pointer.x==70000 && tap.ack==p.sent,
                    "use fresh confirmation and current mode");
            p.reply(tap,FINISHED);
            p.expect(LiveClient.POINTER_DONE);
        }
    }

    private static void recoveryEchoWindow(boolean late) throws Exception {
        try (Peer p = new Peer()) {
            p.pairPointers();
            Frame hello = p.next(HELLO); // Withhold all normal idle replies.
            p.recovering(hello,2);
            Frame idle = p.ready(hello,2,p.videoPort,false);
            // The first three 90 ms retries must not invalidate the original
            // probe while its 330 ms reply window is still open.
            Thread.sleep(late ? 342 : 288);
            p.reply(idle,ECHO);
            if (late) {
                Frame retry = idle, next;
                while ((next=p.receive()).type==IDLE) {
                    check(next.ack==idle.ack && next.stroke==0,"only retry the idle probe");
                    retry = next;
                }
                check(next.type==HELLO && p.client.recovering() && p.recovered.get()==0,
                        "expired ECHO must not resume input");
                // A more recent retry is still from the previous probe round.
                p.reply(retry,ECHO);
                p.recover(p.ready(next,2,p.videoPort,false),false);
            } else {
                String event = p.states.poll(200,TimeUnit.MILLISECONDS);
                check(LiveClient.RECOVERED.equals(event) && !p.client.recovering()
                        && p.recovering.get()==1 && p.recovered.get()==1,
                        "288 ms ECHO must recover in the same probe round, got "+event);
                Thread.sleep(5);
                check(p.client.acceptsDown(0) && !p.client.acceptsDown(2000),"only accept fresh input");
            }
            confirmedTap(p,1,.5f);
        }
    }

    private static void recoveryLimits() throws Exception {
        check(!LiveClient.strokeExpired(29999,-1,false) && LiveClient.strokeExpired(30000,-1,false)
                && !LiveClient.strokeExpired(1000,299,false) && LiveClient.strokeExpired(1000,300,false)
                && !LiveClient.strokeExpired(60000,-1,true) && !LiveClient.strokeExpired(60000,299,true)
                && LiveClient.strokeExpired(60000,300,true),
                "only a held drag is exempt from 30 s, all terminals expire at 300 ms");
        try (Peer p = new Peer()) {
            p.pairPointers();
            synchronized (p.client) {
                for (int i=0;i<5;i++) {
                    p.client.motion(BEGIN,HORIZONTAL,0);
                    p.client.motion(END,HORIZONTAL,.75f);
                }
            }
            Frame hello = p.receive();
            p.recovering(hello,2);
            p.recover(p.ready(hello,2,p.videoPort,false),false);
            p.client.motion(BEGIN,VERTICAL,0);
            p.client.motion(END,VERTICAL,-.67f);
            Frame swipe = p.receive();
            check(swipe.type==ACTIVE && swipe.axis==VERTICAL && swipe.stroke>4,"queue reset without replay");
            p.reply(swipe,ECHO);
            Frame end = p.next(END);
            check(end.position==-67000,"fresh swipe endpoint");
            p.reply(end,FINISHED);
            p.expect(LiveClient.COMPLETED);
        }
        try (Peer p = new Peer()) {
            p.pairPointers();
            p.client.pointer(3,1,2,false,.1f,.1f,.3f,.3f);
            p.next(POINTER_ACTIVE);
            Frame hello = p.next(HELLO);
            p.recovering(hello,2);
            p.ready(hello,2,p.videoPort,false);
            p.client.close();
            check(p.receive().type==BYE,"user close during recovery");
            p.expect("closed");
            check(p.recovered.get()==0 && !p.client.pointerSupported(),"closed without replaying drag");
        }
    }

    private static void interruptedDrag() throws Exception {
        try (Peer p = new Peer()) {
            p.pairPointers();
            p.client.pointer(3,1,2,false,.1f,.1f,.3f,.3f);
            Frame active = p.next(POINTER_ACTIVE);
            p.reply(active,ECHO);
            p.expect(LiveClient.POINTER_ACK);
            long start = System.nanoTime();
            Frame hello = p.next(HELLO);
            p.recovering(hello,2);
            check(!p.client.confirmDrag(),"retired drag cannot be renewed");
            while (System.nanoTime()-start < 2_200_000_000L) {
                p.client.pointer(3,2,2,false,.1f,.1f,.7f,.7f);
                p.client.pointer(1,3,2,false,.6f,.6f,.6f,.6f);
                hello = p.receive();
                check(hello.type==HELLO && hello.position==2 && hello.stroke==0,
                        "outage must only send approval probes");
            }
            p.reply(active,ECHO); // A delayed progress receipt cannot reopen the drag.
            p.recover(p.ready(hello,2,p.videoPort,false),false);
            p.client.pointer(3,3,2,false,.1f,.1f,.8f,.8f);
            p.client.pointer(1,3,2,false,.5f,.5f,.5f,.5f);
            Frame tap = p.next(POINTER_END);
            check(tap.stroke==2 && tap.axis==1 && tap.pointer.x==50000,"only a fresh tap after recovery");
            p.reply(tap,FINISHED);
            p.expect(LiveClient.POINTER_DONE);
            check(p.pointerTerminals.get()==1,"stale drag never committed");
        }
    }

    private static void lostDragContact() throws Exception {
        try (Peer p = new Peer()) {
            p.pairPointers();
            long start = System.nanoTime();
            p.client.pointer(3,1,2,false,.1f,.2f,.4f,.5f);
            Frame f;
            while ((f=p.receive()).type==POINTER_ACTIVE) {
                p.reply(f,ECHO);
                check(System.nanoTime()-start<1_500_000_000L,"UDP echoes alone must not sustain a drag");
            }
            check(f.type==POINTER_CANCEL && f.stroke==1 && System.nanoTime()-start>=990_000_000L,
                    "UI confirmation expired despite healthy network");
            p.reply(f,FINISHED);
            p.expect(LiveClient.POINTER_CANCELLED);
            check(!p.client.confirmDrag() && p.recovering.get()==0,"contact loss is not network loss");
            confirmedTap(p,2,.5f);
        }
    }

    private static void timeout() throws Exception {
        try (Peer p = new Peer()) {
            p.pair(false);
            p.client.motion(BEGIN,HORIZONTAL,0);
            p.client.motion(END,HORIZONTAL,1);
            // No ACTIVE acknowledgements. A lost connection cannot turn into an END.
            long start = System.nanoTime();
            Frame hello = p.next(HELLO);
            p.recovering(hello,2);
            Frame f;
            while ((f=p.receive()).type != BYE) {
                check(f.type==HELLO && System.nanoTime()-start < 7_000_000_000L,
                        "no action replay or indefinite retry");
            }
            check(System.nanoTime()-start >= 5_800_000_000L,"allow six seconds for recovery");
            p.expect("closed");
            check(p.terminals.get()==0,"no false completion");
        }
    }

    private static void readyWithoutEcho() throws Exception {
        try (Peer p = new Peer()) {
            p.pairPointers();
            long start = System.nanoTime();
            p.client.motion(BEGIN,HORIZONTAL,0);
            p.client.motion(END,HORIZONTAL,-.8f);
            p.reply(p.next(ACTIVE),ECHO);
            Frame end = p.next(END), f = end;
            int repeats = 0;
            while ((f=p.receive()).type!=HELLO) {
                check(f.type==END && f.stroke==end.stroke && f.position==end.position && ++repeats<20,
                        "unconfirmed END keeps its original stroke and endpoint");
            }
            p.recovering(f,2);
            Frame late = p.reply(end,FINISHED);
            p.send(late);
            int probes = 0, idles = 0;
            // A Mac answering HELLO but not IDLE must not renew the session indefinitely.
            do {
                if (f.type==HELLO) {
                    probes++;
                    p.send(new Frame(READY,2,false,p.clientId,++p.sent,f.seq,0,p.videoPort));
                } else {
                    check(f.type==IDLE,"no replay after the first recovery HELLO");
                    idles++;
                }
                check(System.nanoTime()-start<7_000_000_000L,"READY alone prolonged recovery");
                f = p.receive();
            } while (f.type!=BYE);
            p.expect("closed");
            check(probes>=2 && idles>=2 && p.recovered.get()==0 && p.terminals.get()==0,
                    "neither late FINISHED nor READY alone is a successful recovery");
        }
    }

    // Optional wall-clock run. The default suite tests these exact limits without a 30 s delay.
    private static void longHold() throws Exception {
        try (Peer p = new Peer()) {
            p.pairPointers();
            long start = System.nanoTime();
            p.client.pointer(3,1,2,false,.1f,.2f,.4f,.5f);
            long lastContact = start;
            while (System.nanoTime()-start<31_000_000_000L) {
                Frame f = p.receive();
                check(f.type==POINTER_ACTIVE && f.stroke==1 && f.axis==3,"held drag must not commit");
                p.reply(f,ECHO);
                if (System.nanoTime()-lastContact >= 250_000_000L) {
                    check(p.client.confirmDrag(),"stationary drag lost");
                    lastContact = System.nanoTime();
                }
            }
            p.client.pointer(3,2,2,false,.1f,.2f,.5f,.6f);
            Frame moved = p.next(POINTER_ACTIVE);
            check(moved.stroke==1 && moved.pointer.u==50000,"movement after a long stationary hold");
            p.reply(moved,ECHO);
            p.client.pointer(3,3,2,false,.1f,.2f,.5f,.6f);
            Frame end = p.next(POINTER_END);
            check(end.stroke==1 && end.axis==3 && end.pointer.v==60000,"drag preserves final coordinates");
            p.reply(end,FINISHED);
            p.expect(LiveClient.POINTER_DONE);
            check(p.recovering.get()==0 && !p.client.confirmDrag(),"no recovery or residual hold");
            confirmedTap(p,2,.6f);
            System.out.println("PASS   真实计时静止拖动 31 秒后仍可移动和松手，未中断，后续点按正常");
        }
    }

    private static void cancelBeforeEcho() throws Exception {
        try (Peer p = new Peer()) {
            p.pair(false);
            p.client.motion(BEGIN,HORIZONTAL,0);
            p.client.motion(UPDATE,HORIZONTAL,-.8f);
            Frame active = p.next(ACTIVE);
            // Drop all active echoes. Cancellation must not wait for another echo or a timeout.
            p.client.motion(CANCEL,HORIZONTAL,-.8f);
            Frame cancel = p.next(CANCEL);
            check(cancel.stroke == active.stroke && cancel.position == -80000,"cancel without echo");
            p.reply(cancel,FINISHED);
            p.expect(LiveClient.RETRACTED);
        }
    }

    public static void main(String[] args) throws Exception {
        if (args.length==1 && "--long-hold".equals(args[0])) {
            longHold();
            return;
        }
        format();
        capabilities();
        pointerTransport();
        pointerSafety();
        pointerQueue();
        meshVideo();
        productPause(IDLE);
        productPause(ACTIVE);
        productPause(END);
        System.out.println("PASS   TLP1 空闲、手势中、松手后三种停发均需两轮新心跳，拒绝迟到终点和旧输入，主机停控后须重新放行和落指");
        meshDelay();
        System.out.println("PASS   私网 800–1200 ms 延迟下保留视频、触控能力和空闲连接，过期拖动不恢复");
        heldSwipeTiming();
        relayHeldSwipe(false);
        relayHeldSwipe(true);
        System.out.println("PASS   TL4 三指按住时有界续传，连续丢失八次回执后仍可确认，持续失联超时停发且不重放");
        relayJitter(false);
        relayJitter(true);
        System.out.println("PASS   443 迟到心跳和进度回执不提前打断手势、不延长有效期、不能单独触发松手");
        relayDelayedSwipe(false);
        relayDelayedSwipe(true);
        relayMovePause(true,false);
        relayMovePause(false,false);
        relayMovePause(true,true);
        relayMoveBoundary(false,false);
        relayMoveBoundary(false,true);
        relayMoveBoundary(true,false);
        relayMoveMixedQueue();
        System.out.println("PASS   TL4 单指移动过期立即停发，新心跳与重新落指恢复，持续失联及混合操作完整确认");
        relayMoveHandoff(true,false);
        relayMoveHandoff(false,false);
        relayMoveHandoff(false,true);
        relayUnsentSwipe();
        System.out.println("PASS   TL4 移动取消后仅接收新三指进度，过期抬手不补发，提交与终点各阶段计数");
        relayLateSwipe(false,false);
        relayLateSwipe(true,false);
        relayLateSwipe(false,true);
        queryReleasedSwipe(READY_FINISHED,false);
        queryReleasedSwipe(READY_SEALED,false);
        queryReleasedSwipe(READY_FINISHED,true);
        queryReleasedSwipe(READY_SEALED,true);
        System.out.println("PASS   终点回执全丢后查询一次，区分完成、中止和未知，拒绝错笔、旧序号、错端口和跨模式回执");
        relayLostTerminal();
        relayRotation();
        queuedTerminal(25,195,210,true,true);
        relayDragSafety(false);
        relayDragSafety(true);
        System.out.println("PASS   443 三指终点首发后 800 ms 内只确认匹配结果，指针 450 ms，松手 300 ms 停发，过期输入不恢复");
        loss();
        abortAndStop();
        cancelBeforeEcho();
        lostTerminal();
        queuedTerminal(115,100,110,true);
        queuedTerminal(115,100,110,false);
        // Same initial END timing, but both gesture round trips exceed 150 ms.
        queuedTerminal(35,180,180,true);
        System.out.println("PASS   连续点按和快滑，松手 300 毫秒后停止重发，迟到回执仅确认一次，丢失回执仍触发恢复");
        for (int lost=1; lost<=2; lost++) {
            shortIdleLoss(lost,false);
            shortIdleLoss(lost,true);
        }
        System.out.println("PASS   配对后及点按后连续丢失 1–2 次心跳回执，再延迟 45 毫秒，未触发恢复且新点按成功");
        sustainedIdleRtt();
        System.out.println("PASS   持续 210 毫秒往返延迟下，空闲期间未误触发恢复，随后点按仅确认一次");
        heartbeatRecovery();
        recoveryEchoWindow(false);
        recoveryEchoWindow(true);
        System.out.println("PASS   288 毫秒的恢复回执生效，超时及上一轮探测回执仍被拒绝");
        recoveryLimits();
        interruptedDrag();
        lostDragContact();
        System.out.println("PASS   2.2 秒无回执保留配对，拖动中止后不补发，界面失去响应时独立释放");
        timeout();
        readyWithoutEcho();
        System.out.println("PASS   局域网配对、UDP 回环、认证、乱序、丢包、合并、保活、快速松手、终点确认及中断");
        System.out.println("PASS   触控协商、点按重试、移动、拖动、滚动、捏合、转屏与模式切换取消");
        System.out.println("PASS   原连接恢复、旧回执隔离、终态丢失、排队清理、恢复期退出及失联超时");
    }
}
