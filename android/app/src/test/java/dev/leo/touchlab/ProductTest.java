package dev.leo.touchlab;

import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.GeneralSecurityException;
import java.util.Arrays;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;
import javax.crypto.Cipher;
import javax.crypto.Mac;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;
import static dev.leo.touchlab.LiveWire.*;

/** Synthetic product approval and input, never connects to a desktop. */
public final class ProductTest {
    private static final String TEST_KEY = "00112233445566778899aabbccddeeff";

    private static void target() {
        ControlTarget state = new ControlTarget();
        ControlTarget.Screen a = new ControlTarget.Screen(1,"内建屏",3024,1964,0,0);
        ControlTarget.Screen b = new ControlTarget.Screen(2,"外接屏",2560,1440,-2560,0);
        assert state.offer(new ControlTarget.Screen[]{a,b},1,true);
        int first = state.select(1), second = state.select(2);
        assert !state.target(first,1,2,true,true);
        assert !state.target(second,1,2,true,true);
        assert state.target(second,2,3,true,false);
        assert !state.confirm(second,3,true,true);
        state.rendered(2,4);
        assert state.frameToConfirm() == 0;
        state.rendered(3,5);
        assert state.frameToConfirm() == 5;
        assert state.frameToConfirm() == 0;
        assert !state.confirm(second,3,false,false);
        assert state.confirm(second,3,true,false);
        assert state.active() && !state.swipe() && state.visible() == 2;
        state.tapped(10);
        state.tapped(11);
        assert !state.grant(3,10,92);
        assert !state.grant(2,11,93);
        assert state.grant(3,11,94);
        assert !state.grant(3,11,95);
        assert state.allocateEdit(94) == 1;
        assert state.allocateEdit(94) == 2;
        assert state.edited(3,94,1,true);
        assert !state.edited(3,94,1,true);
        assert state.edited(3,94,3,true) && state.focus() == 0;
        state.tapped(12);
        assert state.grant(3,12,96);
        for (int i=1; i<=8; i++) assert state.allocateEdit(96) == i;
        assert state.allocateEdit(96) == 0;
        int third = state.select(1);
        assert !state.active() && state.focus() == 0 && state.allocateEdit(96) == 0;
        assert !state.edited(3,96,2,true);
        state.rendered(4,8);
        assert state.target(third,1,4,true,true);
        assert state.frameToConfirm() == 8;
        assert state.surfaceReset(); // Frame sent, control reply still in flight.
        assert !state.confirm(third,4,true,true);
        state.rendered(4,9);
        assert state.frameToConfirm() == 0;
        state.suspend();
        assert !state.active() && !state.confirm(third,4,true,true);
        assert state.target(third,1,5,false,false);
        state.rendered(5,10);
        assert state.frameToConfirm() == 10;
        assert state.confirm(third,5,false,false) && state.ready() && !state.active();
        state.tapped(14);
        assert !state.grant(5,14,99);
        assert state.offer(new ControlTarget.Screen[]{b},6,true);
        assert !state.active() && !state.ready() && state.find(1) == null;
        ControlTarget.Frames frames = new ControlTarget.Frames();
        frames.add(3280,88);
        frames.add(3290,89);
        assert frames.rendered(3000) == 0 && frames.rendered(3290) == 89 && frames.rendered(3280) == 0;
    }

    private static void recovery() {
        ControlTarget state = new ControlTarget();
        ControlTarget.Screen a = new ControlTarget.Screen(1,"内建屏",3024,1964,0,0);
        assert state.offer(new ControlTarget.Screen[]{a},1,true);
        int request = state.select(1);
        assert state.target(request,1,2,true,true);
        assert !state.surfaceReset(); // Initial surface creation is not a recovery.
        state.rendered(2,17);
        assert state.frameToConfirm() == 17 && state.confirm(request,2,true,true);
        state.tapped(5);
        assert state.grant(2,5,7);
        assert state.allocateEdit(7) == 1;
        assert state.revoked(2,4,7) == ControlTarget.Revocation.STALE;
        assert state.revoked(1,5,7) == ControlTarget.Revocation.STALE;
        assert state.revoked(2,5,6) == ControlTarget.Revocation.STALE;
        assert state.outstanding() == 1;
        assert state.revoked(2,5,7) == ControlTarget.Revocation.UNCONFIRMED;
        assert state.revoked(2,5,7) == ControlTarget.Revocation.STALE;
        assert !state.edited(2,7,1,false) && state.focus() == 0;
        state.tapped(6);
        assert state.revoked(2,6,0) == ControlTarget.Revocation.CLEARED;
        state.tapped(7);
        assert state.grant(2,7,8) && state.allocateEdit(8) == 1;
        assert state.edited(2,8,1,true);
        assert state.revoked(2,7,8) == ControlTarget.Revocation.CLEARED;
        assert state.surfaceReset(); // Hidden while control UDP is still fresh.
        assert !state.active();
        assert state.surfaceReset(); // Same generation returns, send resume.
        state.rendered(2,18);
        assert state.frameToConfirm() == 0 && !state.confirm(request,2,true,true);
        state.suspend();
        assert !state.target(request,1,2,true,true);
        assert state.target(request,1,3,true,true);
        assert !state.surfaceReset();
        state.rendered(3,1);
        assert state.frameToConfirm() == 1 && state.confirm(request,3,true,true);
        assert state.surfaceReset();
        assert state.target(request,1,4,true,true); // Host already advanced, no extra resume.
        assert !state.surfaceReset();
        state.rendered(4,5);
        assert state.frameToConfirm() == 5 && state.confirm(request,4,true,true);
    }

    private static void inputPause() {
        ControlTarget state = new ControlTarget();
        ControlTarget.Screen a = new ControlTarget.Screen(1,"内建屏",3024,1964,0,0);
        ControlTarget.Screen b = new ControlTarget.Screen(2,"外接屏",2560,1440,-2560,0);
        assert state.offer(new ControlTarget.Screen[]{a,b},1,true);
        int id = state.select(1);
        assert state.target(id,1,2,true,true);
        state.rendered(2,1);
        assert state.frameToConfirm() == 1 && state.confirm(id,2,true,true);
        state.tapped(2);
        assert state.grant(2,2,3) && state.allocateEdit(3) == 1;
        state.pauseInput();
        assert state.inputPaused() && state.ready() && !state.active();
        assert state.visible() == 1 && state.epoch() == 2 && state.frameToConfirm() == 0;
        assert state.focus() == 0 && state.tap() == 0 && state.outstanding() == 0;
        assert !state.edited(2,3,1,true) && !state.grant(2,2,4);
        state.tapped(3);
        assert state.tap() == 0 && !state.resumeInput(2,true,false);
        assert state.confirm(id,2,true,true) && !state.active(); // Permission update alone is insufficient.
        assert !state.resumeInput(2,false,true) && !state.resumeInput(3,true,true);
        assert state.resumeInput(2,true,true) && state.active() && state.swipe();
        assert !state.grant(2,2,3) && state.allocateEdit(3) == 0;
        state.tapped(4);
        assert state.grant(2,4,6) && state.allocateEdit(6) == 1;
        assert !state.hold(id,1,2,true,true,false);
        assert !state.hold(id+1,1,2,true,true,true);
        assert !state.hold(id,2,2,true,true,true);
        assert !state.hold(id,1,1,true,true,true);
        assert !state.hold(id,1,2,false,true,true) && state.focus() == 6;
        assert state.hold(id,1,2,true,false,true);
        assert state.ready() && state.held() && state.inputPaused() && !state.active();
        assert state.tap() == 0 && state.focus() == 0 && state.outstanding() == 0;
        assert !state.hold(id,1,2,true,false,true) && !state.edited(2,6,1,true);
        assert state.confirm(id,2,true,true) && state.held() && !state.resumeInput(2,true,true);
        assert !state.hold(id,2,2,true,true,false) && !state.hold(id,1,3,true,true,false);
        assert state.hold(id,1,2,true,false,false) && !state.held();
        assert !state.active() && !state.resumeInput(2,true,false);
        assert !state.resumeInput(2,false,true) && state.resumeInput(2,true,true);
        assert !state.swipe() && !state.grant(2,4,6);
        state.pauseInput();
        assert state.hold(id,1,2,true,true,true) && !state.resumeInput(2,true,true);
        assert state.surfaceReset() && !state.held() && !state.resumeInput(2,true,true);
        assert !state.hold(id,1,2,true,true,false);
        state.rendered(2,2);
        assert state.frameToConfirm() == 0;
        state.interrupt();
        assert state.interrupted() && !state.ready();
        assert !state.target(id,2,3,true,true) && !state.target(id,1,2,true,true);
        state.rendered(3,4);
        assert state.target(id,1,3,true,false);
        assert !state.hold(id,1,3,true,false,true);
        state.interrupt(); // Duplicate outage callback must not drop the replacement.
        assert state.frameToConfirm() == 0 && !state.confirm(id,3,true,false);
        assert state.finishInterruption() && !state.active();
        assert state.frameToConfirm() == 4 && state.confirm(id,3,true,false);
        assert state.active() && !state.swipe();
        state.interrupt();
        assert !state.finishInterruption() && !state.ready(); // No replacement, request resume.
        assert state.target(id,1,4,true,true);
        state.rendered(4,5);
        assert state.frameToConfirm() == 5 && state.confirm(id,4,true,true);
        assert state.hold(id,1,4,true,true,true);
        state.suspend(); // Manual pause.
        assert !state.held() && !state.resumeInput(4,true,true) && !state.confirm(id,4,true,true);
        state.interrupt();
        assert state.target(id,1,5,true,true);
        state.rendered(5,6);
        assert !state.surfaceReset() && state.finishInterruption() && state.frameToConfirm() == 0;
        state.rendered(5,7);
        assert state.frameToConfirm() == 7 && state.confirm(id,5,true,true);
        assert state.hold(id,1,5,true,true,true);
        int next = state.select(2);
        assert !state.held() && !state.hold(id,1,5,true,true,false);
        assert !state.resumeInput(5,true,true) && !state.confirm(id,5,true,true);
        assert state.target(next,2,6,false,false);
        state.rendered(6,1);
        assert state.frameToConfirm() == 1 && state.confirm(next,6,false,false);
        state.pauseInput();
        assert state.ready() && !state.hold(next,2,6,true,true,true);
        assert !state.resumeInput(6,true,true) && !state.active();
        state.interrupt();
        assert state.offer(new ControlTarget.Screen[]{a},7,true);
        assert !state.interrupted() && !state.ready() && !state.target(next,2,8,true,true);
    }

    private static void verification() {
        ControlTarget state = new ControlTarget();
        ControlTarget.Screen a = new ControlTarget.Screen(1,"内建屏",3024,1964,0,0);
        ControlTarget.Screen b = new ControlTarget.Screen(2,"外接屏",2560,1440,-2560,0);
        assert state.offer(new ControlTarget.Screen[]{a,b},1,true);
        int id = state.select(2);
        assert state.target(id,2,2,true,false);
        assert !state.requestVerification(id,2,2);
        state.rendered(2,7);
        assert state.frameToConfirm() == 7 && state.confirm(id,2,true,false);
        assert !state.canVerify() && !state.requestVerification(id,2,2); // Old host.
        assert state.confirm(id,2,true,false,true,false);
        assert state.canVerify() && !state.swipe() && !state.requested();
        assert !state.requestVerification(id+1,2,2);
        assert !state.requestVerification(id,1,2);
        assert !state.requestVerification(id,2,1);
        assert state.requestVerification(id,2,2) && !state.requestVerification(id,2,2);
        assert state.requested() && !state.checking() && !state.swipe();
        state.verificationDeclined();
        assert !state.requested() && !state.checking() && !state.swipe();
        state.pauseInput();
        assert !state.canVerify() && !state.requestVerification(id,2,2);
        assert state.resumeInput(2,true,true) && state.requestVerification(id,2,2);
        assert !state.confirm(id,1,true,true,false,true) && !state.swipe();
        assert state.confirm(id,2,true,true,false,true);
        assert !state.requested() && state.checking() && state.swipe() && !state.awaitingResult();
        assert !state.requestVerification(id,2,2);
        assert state.hold(id,2,2,true,true,true,false,true);
        assert state.hold(id,2,2,true,true,false,false,true);
        assert state.resumeInput(2,true,true) && state.checking() && !state.awaitingResult();
        state.trialReleased();
        assert state.awaitingResult() && !state.requestVerification(id,2,2);
        assert state.hold(id,2,2,true,false,true,false,true);
        assert state.hold(id,2,2,true,false,false,false,true);
        assert state.resumeInput(2,true,true) && state.checking() && state.awaitingResult();
        assert state.confirm(id,2,true,false,true,false); // Failed trial.
        assert !state.awaitingResult() && !state.checking() && !state.swipe() && state.canVerify();
        assert state.confirm(id,2,true,true,false,true); // Mac started its own trial.
        state.trialReleased();
        assert state.confirm(id,2,true,true,false,false) && state.swipe() && !state.checking();
        assert !state.requestVerification(id,2,2);
        assert state.confirm(id,2,true,false,true,false) && state.requestVerification(id,2,2);
        state.interrupt();
        assert !state.requested() && !state.canVerify() && !state.requestVerification(id,2,2);
        assert state.target(id,2,3,true,false) && state.finishInterruption();
        state.rendered(3,1);
        assert state.frameToConfirm() == 1 && state.confirm(id,3,true,false,true,false);
        assert !state.requestVerification(id,2,2);
        assert state.requestVerification(id,2,3) && state.surfaceReset();
        assert !state.canVerify() && !state.requested() && !state.checking();
        int next = state.select(1);
        assert !state.requestVerification(id,2,3);
        assert state.target(next,1,4,false,false);
        state.rendered(4,2);
        assert state.frameToConfirm() == 2 && state.confirm(next,4,false,false,true,false);
        assert !state.canVerify() && !state.requestVerification(next,1,4);
        assert state.offer(new ControlTarget.Screen[]{a},5,true);
        next = state.select(1);
        assert state.target(next,1,6,true,false);
        state.rendered(6,1);
        assert state.frameToConfirm() == 1 && state.confirm(next,6,true,false,true,false);
        assert !state.canVerify() && !state.requestVerification(next,1,6);
    }

    private static void editor() {
        StringBuilder seen = new StringBuilder();
        ImeCommit.Sink sink = new ImeCommit.Sink() {
            public void edit(String op,String text) { seen.append(text == null ? op : text); }
            public void invalid() { seen.append("invalid"); }
            public void dismiss() { seen.append("dismiss"); }
        };
        ImeCommit editor = new ImeCommit(true,sink);
        editor.begin();
        editor.begin();
        editor.commit("bei jing",0);
        editor.end();
        assert !editor.available() && seen.length() == 0;
        editor.end();
        editor.commit("北京",1);
        editor.commit("👨‍👩‍👧‍👦",2);
        editor.commit("\n",20);
        editor.enter(26,true);
        editor.backspace(60,false);
        editor.backspace(65,true);
        editor.revoke();
        editor.commit("旧输入",99);
        assert seen.toString().equals("北京👨‍👩‍👧‍👦newlinebackspace");
        assert !ImeCommit.allowed("\ud800",true) && !ImeCommit.allowed("\n",false);
        assert !ImeCommit.allowed("a\r\nb",false) && !ImeCommit.allowed("a\u0000b",true);
        assert !ImeCommit.allowed(new String(new char[1400]).replace('\0','北'),true);
        assert ImeCommit.allowed(new String(new char[4096]).replace('\0','A'),false);
        ImeCommit line = new ImeCommit(false,sink);
        line.enter(80,true);
        assert seen.toString().endsWith("dismiss");
    }

    private static void stream(Invite invite) throws Exception {
        final long client = 0x0123456789abcdefL;
        SessionCipher cipher = new SessionCipher(invite.key,client);
        byte[] record = "{\"n\":1,\"t\":\"hi\"}".getBytes(StandardCharsets.UTF_8);
        byte[] packet = cipher.seal(record);
        assert packet.length == record.length+28 && !Arrays.equals(cipher.seal(record),packet);
        try { cipher.open(packet); throw new AssertionError(); } catch (GeneralSecurityException expected) {}
        for (String role : new String[]{"pad","mac"}) {
            Mac mac = Mac.getInstance("HmacSHA256");
            mac.init(new SecretKeySpec(invite.key.getEncoded(),"HmacSHA256"));
            mac.update(("TLP1/"+role).getBytes(StandardCharsets.US_ASCII));
            byte[] key = mac.doFinal(ByteBuffer.allocate(8).putLong(client).array());
            Cipher peer = Cipher.getInstance("AES/GCM/NoPadding");
            if (role.equals("pad")) {
                peer.init(Cipher.DECRYPT_MODE,new SecretKeySpec(key,"AES"),new GCMParameterSpec(128,packet,0,12));
                assert Arrays.equals(record,peer.doFinal(packet,12,packet.length-12));
            } else {
                peer.init(Cipher.ENCRYPT_MODE,new SecretKeySpec(key,"AES"),new GCMParameterSpec(128,new byte[12]));
                byte[] reply = ByteBuffer.allocate(record.length+28).put(new byte[12]).put(peer.doFinal(record)).array();
                assert Arrays.equals(record,cipher.open(reply));
                reply[16] ^= 1;
                try { cipher.open(reply); throw new AssertionError(); } catch (GeneralSecurityException expected) {}
            }
        }
    }

    private static void udp() throws Exception {
        try (DatagramSocket socket = new DatagramSocket(0,InetAddress.getByName("127.0.0.1"))) {
            socket.setSoTimeout(2000);
            String raw = "TL1|127.0.0.1|"+socket.getLocalPort()+"|"+TEST_KEY;
            Invite invite = new Invite(raw);
            stream(invite);
            LiveWire wire = new LiveWire(invite);
            LinkedBlockingQueue<Integer> states = new LinkedBlockingQueue<>();
            LiveClient client = new LiveClient((state,info,rtt,live,progress) -> {
                if (state == LiveClient.CONNECTED && live) states.add(1);
            });
            try {
                client.enableProduct();
                client.connect(raw);
                DatagramPacket d = new DatagramPacket(new byte[89],89);
                socket.receive(d);
                Frame f = wire.open(d.getData(),d.getLength());
                assert f.type == HELLO && f.position == 3;
                int video = socket.getLocalPort() == 50001 ? 50002 : 50001;
                byte[] downgrade = wire.seal(new Frame(READY,2,false,f.client,1,f.seq,0,video));
                socket.send(new DatagramPacket(downgrade,68,d.getSocketAddress()));
                byte[] accept = wire.seal(new Frame(READY,3,true,f.client,2,f.seq,0,video));
                socket.send(new DatagramPacket(accept,68,d.getSocketAddress()));
                assert states.poll(1,TimeUnit.SECONDS) != null;
                assert !client.canControl(5) && !client.acceptsDown(0);
                client.target(5,true);
                assert client.canControl(5);
                client.pointer(1,3,4,true,.5f,.5f,.5f,.5f);
                assert client.lastTap() == 0;
                client.motion(LiveClient.BEGIN,1,0);
                do {
                    d.setLength(89);
                    socket.receive(d);
                    f = wire.open(d.getData(),d.getLength());
                } while (f.type == IDLE);
                assert f.type == ACTIVE && f.swipeEpoch == 5 && !f.live && f.pointer == null && d.getLength() == 88;
                client.target(0,false);
                assert !client.canControl(5);
            } finally { client.close(); }
        }
    }

    private static void helper() throws Exception {
        Path home = Files.createTempDirectory("tlp1-");
        Path executable = home.resolve("test");
        byte[] bytes = new byte[40];
        Arrays.fill(bytes,(byte)7);
        LinkedBlockingQueue<Integer> received = new LinkedBlockingQueue<>();
        MeshSession session = new MeshSession(new MeshSession.Listener() {
            public void waiting() {}
            public void ready(String local,int video) { received.add(1); }
            public void failed(String error) { received.add(-1); }
            public void session(byte[] packet) { received.add(Arrays.equals(packet,bytes) ? 2 : -2); }
        });
        try {
            Files.write(executable,("#!/bin/sh\n[ \"$TOUCHLAB_SESSION\" = 1 ] || exit 1\nread command\n"
                    +"echo UP\necho READY 30001 30002\nread packet\necho \"$packet\"\nread stop\n")
                    .getBytes(StandardCharsets.US_ASCII));
            assert executable.toFile().setExecutable(true);
            session.enableProduct();
            session.start(executable.toFile(),home.toFile(),new MeshSession.Code(
                    "TL2|relay|30001|192.168.9.2|10.0.0.8|sample_key-123456|"+TEST_KEY));
            assert received.poll(2,TimeUnit.SECONDS) == 1;
            session.send(bytes);
            assert received.poll(2,TimeUnit.SECONDS) == 2;
        } finally {
            session.close();
            assert session.awaitClosed(3000);
            Files.deleteIfExists(executable);
            Files.deleteIfExists(home);
        }
    }

    public static void main(String[] args) throws Exception {
        target();
        recovery();
        inputPause();
        verification();
        editor();
        udp();
        helper();
        System.out.println("PASS   TLP1 选屏、渲染回执、会话加密、能力锁定、三指代次、组词、同屏停控、提前换代与未确认输入撤销");
        System.out.println("PASS   TLP1 手动验证入口、拒绝与重试、单次横滑、停控前后核验状态与旧授权失效");
    }
}
