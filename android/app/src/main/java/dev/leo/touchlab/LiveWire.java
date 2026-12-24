package dev.leo.touchlab;

import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.UnknownHostException;
import java.nio.ByteBuffer;
import java.security.GeneralSecurityException;
import java.security.SecureRandom;
import javax.crypto.BadPaddingException;
import javax.crypto.Cipher;
import javax.crypto.IllegalBlockSizeException;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/** Fixed-size LAN datagrams. Each new invitation carries a fresh key. */
final class LiveWire {
    static final int HELLO = 1, IDLE = 2, ACTIVE = 3, END = 4, CANCEL = 5, BYE = 6;
    static final int POINTER_ACTIVE = 7, POINTER_END = 8, POINTER_CANCEL = 9;
    static final int WAIT = 11, READY = 12, ECHO = 13, FINISHED = 14, GOODBYE = 15, ABORT = 16;
    // A recovery HELLO has no input receipt. Tag its otherwise unused ack
    // with the id of one retired swipe. Legacy peers return ordinary READY.
    static final long QUERY_END = 0x544c5201_00000000L;
    static final int READY_FINISHED = 17, READY_SEALED = 18;
    static final int SIZE = 68, POINTER_SIZE = 88, SCALE = 100000;
    private static final int MAGIC = 0x544c4731, IV_SIZE = 12, TAG_BITS = 128;

    static final class Invite {
        final InetSocketAddress peer;
        final SecretKeySpec key;

        Invite(String pairing) throws UnknownHostException {
            if (pairing == null || pairing.length() > 128) throw new IllegalArgumentException();
            String[] f = pairing.trim().split("\\|",-1);
            if (f.length != 4 || !f[0].equals("TL1") || !f[2].matches("[1-9][0-9]{0,4}")
                    || !f[3].matches("[0-9a-fA-F]{32}")) throw new IllegalArgumentException();
            // Parse numeric octets only. No DNS lookups or non-LAN destinations.
            String[] host = f[1].split("\\.",-1);
            if (host.length != 4) throw new IllegalArgumentException();
            byte[] addr = new byte[4];
            for (int i = 0; i < 4; i++) {
                if (!host[i].matches("0|[1-9][0-9]{0,2}") || Integer.parseInt(host[i]) > 255)
                    throw new IllegalArgumentException();
                addr[i] = (byte)Integer.parseInt(host[i]);
            }
            InetAddress ip = InetAddress.getByAddress(addr);
            if (!ip.isSiteLocalAddress() && !ip.isLoopbackAddress()) throw new IllegalArgumentException();
            peer = new InetSocketAddress(ip,Integer.parseInt(f[2]));
            byte[] raw = new byte[16];
            for (int i = 0; i < raw.length; i++)
                raw[i] = (byte)Integer.parseInt(f[3].substring(2*i,2*i+2),16);
            key = new SecretKeySpec(raw,"AES");
        }
    }

    // The initial anchor and cumulative displacement travel together, even on retries.
    static final class Pointer {
        final int epoch, x, y, u, v;
        private Pointer(int epoch, int x, int y, int u, int v) {
            this.epoch = epoch;
            this.x = x;
            this.y = y;
            this.u = u;
            this.v = v;
        }

        static Pointer sample(int kind, int epoch, float x, float y, float u, float v) {
            if (epoch <= 0 || !within(x,0,1) || !within(y,0,1)) return null;
            switch (kind) {
                case 1: if (u!=x || v!=y) return null; break;
                case 2: case 3: if (!within(u,0,1) || !within(v,0,1)) return null; break;
                case 4: if (!within(u,-1,1) || !within(v,-1,1)) return null; break;
                case 5: if (!within(u,.125f,8) || v!=0) return null; break;
                default: return null;
            }
            return new Pointer(epoch,Math.round(x*SCALE),Math.round(y*SCALE),Math.round(u*SCALE),Math.round(v*SCALE));
        }

        private static boolean within(float value, float min, float max) {
            return value >= min && value <= max;
        }
    }

    static final class Frame {
        final int type, axis, stroke, position;
        final boolean live;
        final long client, seq, ack;
        final Pointer pointer;
        final int swipeEpoch;
        Frame(int type, int axis, boolean live, long client, long seq, long ack, int stroke, int position) {
            this(type,axis,live,client,seq,ack,stroke,position,null);
        }
        Frame(int type, int axis, boolean live, long client, long seq, long ack, int stroke, int position,
              Pointer pointer) {
            this(type,axis,live,client,seq,ack,stroke,position,pointer,0);
        }
        Frame(int type, int axis, boolean live, long client, long seq, long ack, int stroke, int position,
              Pointer pointer, int swipeEpoch) {
            if (swipeEpoch < 0 || (swipeEpoch != 0 && (pointer != null || type < ACTIVE || type > CANCEL
                    || stroke <= 0 || ack <= 0 || axis < 1 || axis > 2))) throw new IllegalArgumentException();
            this.swipeEpoch = swipeEpoch;
            this.type = type;
            this.axis = axis;
            this.live = live;
            this.client = client;
            this.seq = seq;
            this.ack = ack;
            this.stroke = stroke;
            this.position = position;
            this.pointer = pointer;
        }
    }

    private final SecretKeySpec key;
    private final SecureRandom random = new SecureRandom();
    private final Cipher encrypt, decrypt;

    LiveWire(Invite invite) throws GeneralSecurityException {
        key = invite.key;
        encrypt = Cipher.getInstance("AES/GCM/NoPadding");
        decrypt = Cipher.getInstance("AES/GCM/NoPadding");
    }

    long clientId() {
        long id;
        do { id = random.nextLong() & Long.MAX_VALUE; } while (id == 0);
        return id;
    }

    byte[] seal(Frame f) throws GeneralSecurityException {
        byte[] nonce = new byte[IV_SIZE];
        random.nextBytes(nonce);
        Pointer p = f.pointer;
        boolean extended = p != null || f.swipeEpoch != 0;
        ByteBuffer clear = ByteBuffer.allocate(extended ? 60 : 40).putInt(MAGIC).put((byte)f.type).put((byte)f.axis)
                .put((byte)(f.live ? 1 : 0)).put((byte)(f.swipeEpoch == 0 ? 0 : 1)).putLong(f.client).putLong(f.seq)
                .putLong(f.ack).putInt(f.stroke).putInt(f.position);
        if (p != null) clear.putInt(p.epoch).putInt(p.x).putInt(p.y).putInt(p.u).putInt(p.v);
        else if (f.swipeEpoch != 0) clear.putInt(f.swipeEpoch).putLong(0).putLong(0);
        encrypt.init(Cipher.ENCRYPT_MODE,key,new GCMParameterSpec(TAG_BITS,nonce));
        return ByteBuffer.allocate(extended ? POINTER_SIZE : SIZE).put(nonce).put(encrypt.doFinal(clear.array())).array();
    }

    Frame open(byte[] data, int size) throws GeneralSecurityException {
        if ((size != SIZE && size != POINTER_SIZE) || data.length < size) return null;
        decrypt.init(Cipher.DECRYPT_MODE,key,new GCMParameterSpec(TAG_BITS,data,0,IV_SIZE));
        ByteBuffer b;
        try {
            b = ByteBuffer.wrap(decrypt.doFinal(data,IV_SIZE,size-IV_SIZE));
        } catch (BadPaddingException | IllegalBlockSizeException invalid) {
            return null;
        }
        if (b.getInt() != MAGIC) return null;
        int type = b.get(), axis = b.get(), live = b.get(), reserved = b.get();
        long client = b.getLong(), seq = b.getLong(), ack = b.getLong();
        int stroke = b.getInt(), position = b.getInt();
        if (live < 0 || live > 1 || client <= 0 || seq <= 0 || ack < 0
                || stroke < 0 || axis < 0 || position < -SCALE || position > SCALE)
            return null;
        if (reserved == 1 && size == POINTER_SIZE && type >= ACTIVE && type <= CANCEL
                && stroke > 0 && ack > 0 && axis >= 1 && axis <= 2) {
            int epoch = b.getInt();
            if (epoch <= 0 || b.getLong() != 0 || b.getLong() != 0) return null;
            return new Frame(type,axis,live==1,client,seq,ack,stroke,position,null,epoch);
        }
        if (reserved != 0) return null;
        boolean pointer = type >= POINTER_ACTIVE && type <= POINTER_CANCEL;
        if (pointer != (size == POINTER_SIZE)) return null;
        if (pointer) {
            if (position != 0 || stroke == 0 || ack == 0 || (axis == 1 && type != POINTER_END)) return null;
            Pointer p = Pointer.sample(axis,b.getInt(),b.getInt()/(float)SCALE,b.getInt()/(float)SCALE,
                    b.getInt()/(float)SCALE,b.getInt()/(float)SCALE);
            return p == null ? null : new Frame(type,axis,live==1,client,seq,ack,stroke,0,p);
        }
        if (axis > 2 && !(axis == 3 && (type == READY || type == READY_FINISHED || type == READY_SEALED)))
            return null;
        return new Frame(type,axis,live == 1,client,seq,ack,stroke,position);
    }
}
