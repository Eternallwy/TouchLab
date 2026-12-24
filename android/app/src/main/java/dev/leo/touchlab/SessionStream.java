package dev.leo.touchlab;

import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.util.JsonReader;
import android.util.JsonToken;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.io.StringReader;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.util.Arrays;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/** One bounded ordered lane per approved client. Never replay an edit after a failure. */
final class SessionStream implements AutoCloseable {
    interface Listener {
        void message(String type, JSONObject body) throws JSONException;
        void failed();
    }

    private final Handler ui = new Handler(Looper.getMainLooper());
    private final ArrayBlockingQueue<JSONObject> queue = new ArrayBlockingQueue<>(12);
    private final AtomicInteger inFlight = new AtomicInteger();
    private final AtomicBoolean closed = new AtomicBoolean();
    private final LiveWire.Invite invite;
    private final MeshSession mesh;
    private final Listener listener;
    private final SessionCipher cipher;
    private final Thread sender;
    private volatile Socket socket;
    private volatile DataOutputStream output;
    private volatile long lastMessage = SystemClock.elapsedRealtime();
    private long incoming, outgoing;

    SessionStream(LiveWire.Invite invite, long client, MeshSession mesh, Listener listener)
            throws GeneralSecurityException {
        this.invite = invite;
        this.mesh = mesh;
        this.listener = listener;
        cipher = new SessionCipher(invite.key,client);
        sender = new Thread(this::writeLoop,"TouchLab-Session-Send");
    }

    void start() {
        if (mesh != null) sender.start();
        else new Thread(this::lan,"TouchLab-Session-LAN").start();
        send("hi","manualKeyboard",true);
        ui.postDelayed(timeout,1000);
    }

    private final Runnable timeout = new Runnable() {
        @Override public void run() {
            if (closed.get()) return;
            if (SystemClock.elapsedRealtime()-lastMessage >= 10_000) fail();
            else ui.postDelayed(this,500);
        }
    };

    private void lan() {
        try (Socket connection = new Socket()) {
            socket = connection;
            if (closed.get()) return;
            connection.setTcpNoDelay(true);
            connection.connect(invite.peer,3500);
            connection.setSoTimeout(10_000);
            output = new DataOutputStream(connection.getOutputStream());
            DataInputStream input = new DataInputStream(connection.getInputStream());
            sender.start();
            while (!closed.get()) {
                int count = input.readInt();
                if (count < SessionCipher.MIN || count > SessionCipher.MAX) throw new IOException();
                byte[] encrypted = new byte[count];
                input.readFully(encrypted);
                receive(encrypted);
            }
        } catch (IOException | RuntimeException disconnected) {
            fail();
        }
    }

    boolean send(String type, Object... fields) {
        if (closed.get()) return false;
        try {
            JSONObject body = new JSONObject().put("t",type);
            for (int i=0; i<fields.length; i+=2) body.put((String)fields[i],fields[i+1]);
            if (queue.offer(body)) return true;
        } catch (JSONException | RuntimeException invalid) {
            // Only a fixed local message may leave this class.
        }
        fail();
        return false;
    }

    private void writeLoop() {
        try {
            while (!closed.get()) {
                JSONObject body = queue.take();
                byte[] json = body.put("n",++outgoing).toString().getBytes(StandardCharsets.UTF_8);
                byte[] encrypted;
                try { encrypted = cipher.seal(json); }
                finally { Arrays.fill(json,(byte)0); }
                if (closed.get()) return;
                if (mesh != null) mesh.send(encrypted);
                else {
                    output.writeInt(encrypted.length);
                    output.write(encrypted);
                    output.flush();
                }
            }
        } catch (InterruptedException ended) {
            Thread.currentThread().interrupt();
        } catch (IOException | GeneralSecurityException | RuntimeException | JSONException ended) {
            fail();
        }
    }

    // Exactly one reader for either transport. Reject sequence gaps before dispatch.
    void receive(byte[] encrypted) {
        if (closed.get()) return;
        try {
            byte[] clear = cipher.open(encrypted);
            JSONObject body;
            try { body = parse(clear); }
            finally { Arrays.fill(clear,(byte)0); }
            if (body.getLong("n") != ++incoming) throw new IOException();
            String type = body.getString("t");
            lastMessage = SystemClock.elapsedRealtime();
            if (type.equals("ping")) { send("pong"); return; }
            if (inFlight.incrementAndGet() > 24) throw new IOException();
            ui.post(() -> {
                inFlight.decrementAndGet();
                if (closed.get()) return;
                try { listener.message(type,body); }
                catch (JSONException | IllegalArgumentException malformed) { fail(); }
            });
        } catch (IOException | GeneralSecurityException | JSONException | RuntimeException invalid) {
            fail();
        }
    }

    // TLP1 objects are at most three levels deep. Numeric strings, duplicate
    // keys, fractional numbers, implicit nulls and trailing data are rejected.
    private static JSONObject parse(byte[] bytes) throws IOException, JSONException {
        String text = StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(bytes)).toString();
        try (JsonReader reader = new JsonReader(new StringReader(text))) {
            Object value = read(reader,0);
            if (!(value instanceof JSONObject) || reader.peek() != JsonToken.END_DOCUMENT) throw new IOException();
            JSONObject obj = (JSONObject)value;
            if (!(obj.opt("n") instanceof Long) || !(obj.opt("t") instanceof String)) throw new IOException();
            return obj;
        }
    }

    private static Object read(JsonReader reader,int level) throws IOException, JSONException {
        if (level > 3) throw new IOException();
        switch (reader.peek()) {
            case BEGIN_OBJECT:
                reader.beginObject();
                JSONObject object = new JSONObject();
                while (reader.hasNext()) {
                    String name = reader.nextName();
                    if (object.has(name)) throw new IOException();
                    object.put(name,read(reader,level+1));
                }
                reader.endObject();
                return object;
            case BEGIN_ARRAY:
                reader.beginArray();
                JSONArray array = new JSONArray();
                while (reader.hasNext()) array.put(read(reader,level+1));
                reader.endArray();
                return array;
            case BOOLEAN: return reader.nextBoolean();
            case NUMBER: return Long.parseLong(reader.nextString());
            case STRING: return reader.nextString();
            default: throw new IOException();
        }
    }

    private void fail() {
        if (stop()) ui.post(listener::failed);
    }

    private boolean stop() {
        if (!closed.compareAndSet(false,true)) return false;
        ui.removeCallbacks(timeout);
        sender.interrupt();
        queue.clear();
        Socket old = socket;
        if (old != null) try { old.close(); } catch (IOException ignored) {}
        return true;
    }

    @Override public void close() { stop(); }
}
