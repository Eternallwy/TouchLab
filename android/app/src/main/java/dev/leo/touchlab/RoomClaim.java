package dev.leo.touchlab;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.Proxy;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.MessageDigest;
import java.security.cert.CertificateException;
import java.security.cert.X509Certificate;
import java.util.Collection;
import java.util.List;
import javax.net.ssl.HttpsURLConnection;
import javax.net.ssl.SSLContext;
import javax.net.ssl.TrustManager;
import javax.net.ssl.X509TrustManager;
import org.json.JSONException;
import org.json.JSONObject;

/** One-shot TLS claim for the private room service. The application key is never uploaded. */
final class RoomClaim {
    interface Listener { void completed(MeshSession.Code code,String failure); }
    private final int port;
    private final String endpoint,room,ticket,pairingKey;
    private final byte[] pin = new byte[32];
    private volatile boolean closed;
    private volatile HttpsURLConnection connection;

    RoomClaim(String invitation) {
        String[] f = invitation.split("\\|",-1);
        if (f.length != 7 || !"TL5".equals(f[0]) || !MeshSession.wanAddress(f[1])
                || MeshSession.privateAddress(f[1]) || !f[2].matches("[1-9][0-9]{2,4}")
                || !f[3].matches("[0-9a-f]{64}") || !f[4].matches("[a-zA-Z0-9_-]{22}")
                || !f[5].matches("[a-zA-Z0-9_-]{43}") || !f[6].matches("[a-fA-F0-9]{32}"))
            throw new IllegalArgumentException();
        port = Integer.parseInt(f[2]);
        if (!allowedPort(port)) throw new IllegalArgumentException();
        endpoint = f[1];
        room = f[4];
        ticket = f[5];
        pairingKey = f[6];
        for (int i=0; i<pin.length; i++) pin[i] = (byte)Integer.parseInt(f[3].substring(i*2,i*2+2),16);
    }

    private static boolean allowedPort(int p) { return p == 443 || p >= 1024 && p <= 65535; }
    String confirmation() { return "远程连接 · "+endpoint+":"+port+"\n"+MeshSession.Code.AUTO_NOTICE; }

    void start(Listener listener) {
        new Thread(() -> {
            MeshSession.Code code = null;
            String error = "无法安全连接配对服务器，请检查网络并重新扫码。";
            try {
                HttpsURLConnection api = (HttpsURLConnection)new URL("https://"+endpoint+":"+port+"/v1/claim")
                        .openConnection(Proxy.NO_PROXY);
                connection = api;
                if (closed) return;
                SSLContext context = SSLContext.getInstance("TLS");
                context.init(null,new TrustManager[]{new Trust()},null);
                api.setSSLSocketFactory(context.getSocketFactory());
                api.setInstanceFollowRedirects(false);
                api.setConnectTimeout(8000);
                api.setReadTimeout(8000);
                api.setUseCaches(false);
                api.setDoOutput(true);
                api.setRequestMethod("POST");
                api.setRequestProperty("Content-Type","application/json");
                api.setRequestProperty("Authorization","Bearer "+ticket);
                byte[] request = new JSONObject().put("room",room).toString().getBytes(StandardCharsets.UTF_8);
                api.setFixedLengthStreamingMode(request.length);
                try (OutputStream out = api.getOutputStream()) {
                    if (closed) return;
                    out.write(request);
                }
                switch (api.getResponseCode()) {
                    case 200:
                        try (InputStream input = api.getInputStream()) { code = parse(input); }
                        break;
                    case 401: case 410: error = "二维码已过期或已被使用，请在 Mac 上重新生成。"; break;
                    case 409: case 429: case 503: error = "服务器繁忙，请稍后重新扫码。"; break;
                }
            } catch (IOException | GeneralSecurityException | JSONException | RuntimeException failed) {
                // No retry of a potentially consumed ticket and no diagnostics containing the request.
            } finally {
                if (connection != null) connection.disconnect();
                connection = null;
            }
            if (!closed) listener.completed(code,error);
        },"TouchLab-Claim").start();
    }

    private MeshSession.Code parse(InputStream input) throws IOException, JSONException {
        ByteArrayOutputStream data = new ByteArrayOutputStream();
        byte[] buffer = new byte[1024];
        for (int n; (n = input.read(buffer)) != -1;) {
            if (data.size() + n > 4096) throw new IOException();
            data.write(buffer,0,n);
        }
        JSONObject body = new JSONObject(data.toString("UTF-8"));
        int next = body.getInt("port"), ttl = body.getInt("ttl");
        if (!room.equals(body.getString("room")) || !allowedPort(next) || next == port || ttl < 1 || ttl > 120)
            throw new IOException();
        return new MeshSession.Code("TL4|wan-auto|"+next+"|"+endpoint+"|"+body.getString("pin")
                +"|"+body.getString("key")+"|udp|"+pairingKey);
    }

    void cancel() {
        closed = true;
        HttpsURLConnection api = connection;
        if (api != null) new Thread(api::disconnect,"TouchLab-Cancel-Claim").start();
    }

    private final class Trust implements X509TrustManager {
        @Override public X509Certificate[] getAcceptedIssuers() { return new X509Certificate[0]; }
        @Override public void checkClientTrusted(X509Certificate[] chain,String auth) throws CertificateException {
            throw new CertificateException();
        }
        @Override public void checkServerTrusted(X509Certificate[] chain,String auth) throws CertificateException {
            if (chain == null || chain.length != 1 || chain[0] == null) throw new CertificateException();
            chain[0].checkValidity();
            try {
                byte[] hash = MessageDigest.getInstance("SHA-256").digest(chain[0].getEncoded());
                if (!MessageDigest.isEqual(hash,pin)) throw new CertificateException();
            } catch (GeneralSecurityException invalid) { throw new CertificateException(); }
            Collection<List<?>> names = chain[0].getSubjectAlternativeNames();
            if (names != null) for (List<?> name : names)
                if (name.size() >= 2 && Integer.valueOf(7).equals(name.get(0)) && endpoint.equals(name.get(1))) return;
            throw new CertificateException();
        }
    }
}
