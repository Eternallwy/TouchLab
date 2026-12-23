package dev.leo.touchlab;

import java.nio.ByteBuffer;
import java.security.GeneralSecurityException;
import java.security.SecureRandom;
import javax.crypto.BadPaddingException;
import javax.crypto.Cipher;
import javax.crypto.IllegalBlockSizeException;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/** Video, feedback, viewport and selective repairs share the video socket. */
final class VideoWire {
    static final int HEADER = 40, CHUNK = 1120, GROUP = 8, MAX_FRAME = 2097152;
    private static final int IV = 12, TAG = 16, TAG_BITS = TAG*8;
    static final int MIN_PACKET = IV + HEADER + TAG, MAX_PACKET = MIN_PACKET + CHUNK;
    static final int IDR = 1, PARITY = 2, PAUSED = 4, SHARING = 5;
    static final int REQUEST_IDR = 1, SWITCH = 2;

    private final long client;
    private final SecretKeySpec key;
    private final SecureRandom random = new SecureRandom();
    private final Cipher encrypt, decrypt;
    private final Packet packet = new Packet();
    private final ByteBuffer plain = ByteBuffer.wrap(packet.bytes);

    // Scratch storage. The receiver copies only validated fragments before the next open().
    static final class Packet {
        final byte[] bytes = new byte[MAX_PACKET];
        int epoch, frame, size, index, count, width, height, flags, display, displays, timestamp;
        boolean key() { return (flags & IDR) != 0; }
        boolean parity() { return (flags & PARITY) != 0; }
        boolean status() { return (flags & PAUSED) != 0; }
    }

    VideoWire(LiveWire.Invite invite, long client) throws GeneralSecurityException {
        this.client = client;
        key = invite.key;
        encrypt = Cipher.getInstance("AES/GCM/NoPadding");
        decrypt = Cipher.getInstance("AES/GCM/NoPadding");
    }

    ByteBuffer feedback(long seq, int epoch, int last, int flags, int lost, int recovered)
            throws GeneralSecurityException {
        return seal(ByteBuffer.allocate(HEADER).putInt(0x544c4331).putLong(client)
                .putLong(seq).putInt(epoch).putInt(last).putInt(flags).putInt(lost).putInt(recovered).array());
    }

    ByteBuffer viewport(long seq, int epoch, int width, int height, int hz)
            throws GeneralSecurityException {
        // Same feedback sequence, independent nonce. Never consume a status echo.
        return seal(ByteBuffer.allocate(HEADER).putInt(0x544c5231).putLong(client)
                .putLong(seq).putInt(epoch).putInt(width).putInt(height).putInt(hz).putInt(0).array());
    }

    ByteBuffer missing(long seq, int epoch, int frame, int base, long mask)
            throws GeneralSecurityException {
        return seal(ByteBuffer.allocate(HEADER).putInt(0x544c4e31).putLong(client)
                .putLong(seq).putInt(epoch).putInt(frame).putInt(base).putLong(mask).array());
    }

    ByteBuffer queueSample(long seq, int epoch, int frame, int delayMs, int receivedBytes, int intervalMs)
            throws GeneralSecurityException {
        return seal(ByteBuffer.allocate(HEADER).putInt(0x544c5131).putLong(client)
                .putLong(seq).putInt(epoch).putInt(frame).putInt(delayMs).putInt(receivedBytes)
                .putInt(intervalMs).array());
    }

    private ByteBuffer seal(byte[] clear) throws GeneralSecurityException {
        byte[] nonce = new byte[IV];
        random.nextBytes(nonce);
        encrypt.init(Cipher.ENCRYPT_MODE,key,new GCMParameterSpec(TAG_BITS,nonce));
        return ByteBuffer.wrap(ByteBuffer.allocate(MIN_PACKET).put(nonce).put(encrypt.doFinal(clear)).array());
    }

    Packet open(byte[] data, int length) throws GeneralSecurityException {
        if (length < MIN_PACKET || length > MAX_PACKET || length > data.length) return null;
        decrypt.init(Cipher.DECRYPT_MODE,key,new GCMParameterSpec(TAG_BITS,data,0,IV));
        int size;
        try {
            size = decrypt.doFinal(data,IV,length-IV,packet.bytes,0);
        } catch (BadPaddingException | IllegalBlockSizeException invalid) {
            return null;
        }
        plain.clear();
        if (size < HEADER || plain.getInt() != 0x544c5631 || plain.getLong() != client) return null;
        Packet p = packet;
        p.epoch = plain.getInt();
        p.frame = plain.getInt();
        p.size = plain.getInt();
        p.index = plain.getShort() & 65535;
        p.count = plain.getShort() & 65535;
        p.width = plain.getShort() & 65535;
        p.height = plain.getShort() & 65535;
        p.flags = plain.get() & 255;
        p.display = plain.get() & 255;
        p.displays = plain.get() & 255;
        if (plain.get() != 0 || p.epoch <= 0 || p.flags > SHARING || p.displays > 16) return null;
        p.timestamp = plain.getInt();
        if (p.flags == PAUSED ? (p.displays != 0 || p.display != 0) : p.display >= p.displays) return null;
        if (p.status()) {
            if (size != HEADER || p.frame != 0 || p.size != 0 || p.index != 0 || p.count != 0
                    || p.width != 0 || p.height != 0) return null;
        } else {
            if (p.frame <= 0 || p.size <= 0 || p.size > MAX_FRAME || p.width < 2 || p.height < 2
                    || p.width > 4096 || p.height > 4096
                    || p.count != (p.size+CHUNK-1)/CHUNK || p.index >= p.count) return null;
            if (p.parity() && (p.index%GROUP != 0 || p.index+1 >= p.count)) return null;
            int expected = p.parity() ? CHUNK : Math.min(CHUNK,p.size-p.index*CHUNK);
            if (size != HEADER + expected) return null;
        }
        return p;
    }
}
