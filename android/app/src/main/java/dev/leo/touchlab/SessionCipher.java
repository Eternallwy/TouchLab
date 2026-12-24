package dev.leo.touchlab;

import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.SecureRandom;
import javax.crypto.Cipher;
import javax.crypto.Mac;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/** TLP1 application encryption. Distinct keys per direction and approved UDP client. */
final class SessionCipher {
    private final SecretKeySpec sender, receiver;
    private final SecureRandom random = new SecureRandom();
    private static final int NONCE = 12, TAG = 16;
    static final int MIN = NONCE + TAG, MAX = 8192;

    SessionCipher(SecretKeySpec key, long client) throws GeneralSecurityException {
        if (client <= 0) throw new IllegalArgumentException();
        sender = derive(key,client,"TLP1/pad");
        receiver = derive(key,client,"TLP1/mac");
    }

    private static SecretKeySpec derive(SecretKeySpec key, long client, String label)
            throws GeneralSecurityException {
        Mac mac = Mac.getInstance("HmacSHA256");
        mac.init(new SecretKeySpec(key.getEncoded(),"HmacSHA256"));
        mac.update(label.getBytes(StandardCharsets.US_ASCII));
        return new SecretKeySpec(mac.doFinal(ByteBuffer.allocate(8).putLong(client).array()),"AES");
    }

    byte[] seal(byte[] payload) throws GeneralSecurityException {
        if (payload.length == 0 || payload.length > MAX - MIN) throw new IllegalArgumentException();
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        byte[] nonce = new byte[NONCE];
        random.nextBytes(nonce);
        cipher.init(Cipher.ENCRYPT_MODE,sender,new GCMParameterSpec(TAG*8,nonce));
        return ByteBuffer.allocate(payload.length + MIN).put(nonce).put(cipher.doFinal(payload)).array();
    }

    byte[] open(byte[] encrypted) throws GeneralSecurityException {
        if (encrypted.length < MIN || encrypted.length > MAX) throw new IllegalArgumentException();
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.DECRYPT_MODE,receiver,new GCMParameterSpec(TAG*8,encrypted,0,NONCE));
        return cipher.doFinal(encrypted,NONCE,encrypted.length-NONCE);
    }
}
