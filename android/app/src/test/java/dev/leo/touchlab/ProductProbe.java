package dev.leo.touchlab;

import java.io.BufferedReader;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.InputStreamReader;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.function.BooleanSupplier;

/** Only the Swift loopback executable supplies this ephemeral invitation. */
public final class ProductProbe {
    static void exchange(SessionCipher cipher, Socket socket, String request, String... expected) throws Exception {
        byte[] record = cipher.seal(request.getBytes(StandardCharsets.UTF_8));
        DataOutputStream out = new DataOutputStream(socket.getOutputStream());
        out.writeInt(record.length);
        out.write(record);
        DataInputStream input = new DataInputStream(socket.getInputStream());
        int count = input.readInt();
        assert count >= SessionCipher.MIN && count <= SessionCipher.MAX;
        byte[] reply = new byte[count];
        input.readFully(reply);
        String response = new String(cipher.open(reply), StandardCharsets.UTF_8);
        for (String field : expected)
            assert response.contains(field + ",") || response.contains(field + "}") : field;
    }

    private static void await(BooleanSupplier ready) throws InterruptedException {
        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(3);
        while (!ready.getAsBoolean()) {
            if (System.nanoTime() >= deadline) throw new AssertionError("TLP1 control timeout");
            Thread.sleep(2);
        }
    }

    private static void controlGap(String pairing) throws Exception {
        CountDownLatch tapped = new CountDownLatch(1);
        LiveClient client = new LiveClient((state,info,rtt,live,progress) -> {
            if (LiveClient.POINTER_DONE.equals(info)) tapped.countDown();
        },32011,true);
        try {
            client.enableProduct();
            client.connect(pairing);
            client.target(19,true);
            await(() -> client.canControl(19));
            await(client::inputPaused);
            assert !client.acceptsDown(0);
            await(() -> client.canControl(19) && client.acceptsDown(0));
            assert !client.acceptsDown(1000);
            client.pointer(DirectTouch.TAP,LiveClient.POINTER_FINISH,19,true,.5f,.5f,.5f,.5f);
            assert tapped.await(2,TimeUnit.SECONDS) : "first tap after control gap";
        } finally {
            client.close();
        }
    }

    public static void main(String[] args) throws Exception {
        String pairing = new BufferedReader(new InputStreamReader(System.in)).readLine();
        LiveWire.Invite invite = new LiveWire.Invite(pairing);
        if (!invite.peer.getAddress().isLoopbackAddress()) throw new IllegalArgumentException();
        SessionCipher cipher = new SessionCipher(invite.key, 11);
        try (Socket s = new Socket(); DatagramSocket udp = new DatagramSocket()) {
            s.connect(invite.peer, 2000);
            s.setSoTimeout(3000);
            exchange(cipher, s, "{\"t\":\"hi\",\"manualKeyboard\":true,\"n\":1}", "\"epoch\":18");
            LiveWire wire = new LiveWire(invite);
            byte[] action = wire.seal(new LiveWire.Frame(
                    LiveWire.ACTIVE, LiveClient.HORIZONTAL, false, 11, 12, 10, 8, 30000, null, 18));
            udp.send(new DatagramPacket(action, action.length, invite.peer));
            // Two ordered messages refer to the same interrupted picture.
            exchange(cipher, s, "{\"t\":\"resume\",\"id\":1,\"epoch\":18,\"n\":2}", "\"epoch\":19", "\"token\":7");
            exchange(cipher, s, "{\"t\":\"resume\",\"id\":1,\"epoch\":18,\"n\":3}", "\"t\":\"ping\"");
            exchange(cipher, s, "{\"t\":\"frame\",\"id\":1,\"epoch\":19,\"frame\":3,\"n\":4}",
                    "\"t\":\"control\"", "\"swipe\":true", "\"keyboard\":true", "\"manualKeyboard\":true", "\"shortcuts\":true");
            // A manual grant is independent of UDP taps. Edits still use only the granted focus.
            exchange(cipher, s, "{\"t\":\"keyboard\",\"tap\":0,\"id\":1,\"token\":7,\"epoch\":19,\"seq\":1,\"n\":5}",
                    "\"t\":\"focus\"", "\"epoch\":19", "\"tap\":0", "\"keyboard\":1", "\"focus\":23");
            exchange(cipher, s, "{\"t\":\"edit\",\"seq\":1,\"op\":\"insert\",\"n\":6,\"epoch\":19,\"focus\":23,\"text\":\"北京🇨🇳\"}",
                    "\"t\":\"edited\"", "\"epoch\":19", "\"focus\":23", "\"seq\":1", "\"ok\":true");
            exchange(cipher, s, "{\"t\":\"edit\",\"seq\":2,\"op\":\"shortcut\",\"n\":7,\"epoch\":19,\"focus\":23,\"text\":\"location\"}",
                    "\"t\":\"edited\"", "\"focus\":23", "\"seq\":2", "\"ok\":true");
            exchange(cipher, s, "{\"t\":\"blur\",\"epoch\":19,\"tap\":0,\"keyboard\":1,\"focus\":23,\"n\":8}",
                    "\"t\":\"blur\"", "\"epoch\":19", "\"tap\":0", "\"keyboard\":1", "\"focus\":23");
            // The next request gets its own refusal, never the previous focus.
            exchange(cipher, s, "{\"t\":\"keyboard\",\"tap\":0,\"id\":1,\"token\":7,\"epoch\":19,\"seq\":2,\"resumeFocus\":23,\"n\":9}",
                    "\"t\":\"blur\"", "\"epoch\":19", "\"tap\":0", "\"keyboard\":2", "\"focus\":0");
            // Android y decreases on an upward swipe. Both strokes use the new display epoch.
            int sequence = 13, stroke = 9;
            for (int position : new int[] {-70000, 70000}) {
                byte[] vertical = wire.seal(new LiveWire.Frame(
                        LiveWire.ACTIVE, LiveClient.VERTICAL, false, 11, sequence++, 10, stroke++, position, null, 19));
                udp.send(new DatagramPacket(vertical, vertical.length, invite.peer));
            }
        }
        controlGap(pairing);
    }
}
