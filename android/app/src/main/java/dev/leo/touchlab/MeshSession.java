package dev.leo.touchlab;

import java.io.BufferedReader;
import java.io.File;
import java.io.IOException;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

/** One foreground preview owns one userspace network. No keys in arguments,
 * logs, diagnostics, or the process environment. All process IO is off UI. */
final class MeshSession implements AutoCloseable {
    static final int MAX_CODE = 512;

    interface Listener {
        void waiting();
        void ready(String localInvite,int videoPort);
        void failed(String reason);
    }

    static boolean isMeshCode(String value) {
        return value!=null && (value.startsWith("TL2|") || isRemoteCode(value));
    }

    static boolean isRemoteCode(String value) {
        return value!=null && (value.startsWith("TL3|") || value.startsWith("TL4|"));
    }

    // SNI for the TL4 control and relay endpoint. The address and certificate pin
    // remain mandatory. Never use a hostname from an invitation for DNS.
    private static boolean relayHost(String host) {
        if (host.length()>126 || !(host.endsWith(".pinggy-free.link")
                || host.endsWith(".pinggy.link") || host.endsWith(".pinggy.io"))) return false;
        for (String label : host.split("\\.",-1))
            if (!label.matches("[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")) return false;
        return true;
    }

    static final class Code {
        final String confirmation;
        // All TL4 modes keep the same input safety limits. Only explicit
        // UDP invitations can negotiate the faster video profile.
        final boolean relay443, auto443, selfHosted, udp;
        static final String AUTO_NOTICE="自动选路会查询 Cloudflare STUN 获取 UDP 映射，优先直连，直连失败时使用中继。";
        private final String command, pairingKey;

        // The automatic helper can use 18 s for registration, 24 s for peer
        // discovery and 18 s for synchronization before its first stats sample.
        int startupSeconds() { return auto443 ? 65 : 45; }

        Code(String value) {
            if (value==null || value.length()>MAX_CODE) throw new IllegalArgumentException();
            String[] fields = value.split("\\|",-1);
            relay443="TL4".equals(fields[0]);
            if (fields.length!=(relay443 ? 8 : 7) || !isMeshCode(value)
                    || !fields[5].matches("[A-Za-z0-9_-]{16,192}")
                    || !fields[fields.length-1].matches("[a-fA-F0-9]{32}")) throw new IllegalArgumentException();
            int control=port(fields[2]);
            String mode=fields[1], endpoint=fields[3];
            auto443=relay443 && "wan-auto".equals(mode);
            udp=relay443 && "udp".equals(fields[6]);
            selfHosted=udp || (relay443 && "ip".equals(fields[6]));
            if (isRemoteCode(value)) {
                if (!wanAddress(endpoint) || !fields[4].matches("[a-f0-9]{64}"))
                    throw new IllegalArgumentException();
                if (selfHosted) {
                    if (!auto443 || privateAddress(endpoint) || (control!=443 && control<1024))
                        throw new IllegalArgumentException();
                } else if (relay443 && (control!=443 || !(auto443 || "wan-relay".equals(mode)) || !relayHost(fields[6])))
                    throw new IllegalArgumentException();
                String route;
                switch (mode) {
                    case "wan-auto": route="自动选路"; break;
                    case "wan-direct": route="直连"; break;
                    case "wan-relay": route="中继"; break;
                    default: throw new IllegalArgumentException();
                }
                confirmation="远程连接 · "+route+" · "+endpoint+":"+control
                        +(udp ? "\n自管中继 · 优先 UDP，失败回退 TCP" : selfHosted ? "\n自管中继 · 使用上述公网地址" : relay443 ? "\n中继域名 · "+fields[6] : "")
                        +(auto443 ? "\n"+AUTO_NOTICE : "");
            } else {
                if (!("direct".equals(mode) || "relay".equals(mode))
                        || !privateAddress(endpoint) || !privateAddress(fields[4]) || endpoint.equals(fields[4]))
                    throw new IllegalArgumentException();
                confirmation="本地私网 · "+("direct".equals(mode) ? "直连" : "中继");
            }
            // Field 4 is a certificate pin for TL3/TL4 or the device's LAN IP for TL2.
            // The gesture key must never be sent to the networking helper.
            command="pad "+mode+" "+control+" "+endpoint+" "+fields[4]+" "+fields[5]
                    +(relay443 ? " "+fields[6] : "")+"\n";
            pairingKey=fields[fields.length-1];
        }
    }

    private static int[] address(String ip) {
        if (ip==null || ip.length()>15) return null;
        String[] parts=ip.split("\\.",-1);
        if (parts.length!=4) return null;
        int[] octets=new int[4];
        for (int i=0;i<4;i++) {
            if (!parts[i].matches("0|[1-9][0-9]{0,2}")) return null;
            octets[i]=Integer.parseInt(parts[i]);
            if (octets[i]>255) return null;
        }
        return octets;
    }

    static boolean privateAddress(String ip) {
        int[] parts=address(ip);
        if (parts==null) return false;
        int a=parts[0], b=parts[1];
        return a==10 || (a==172 && b>=16 && b<=31) || (a==192 && b==168);
    }

    // No hostname resolution or alternate numeric encodings. A pinned control
    // service may be public or hosted on the local network.
    private static boolean wanAddress(String ip) {
        int[] parts=address(ip);
        if (parts==null) return false;
        int a=parts[0], b=parts[1], c=parts[2];
        if (a==0 || a==127 || a>=224 || (a==169 && b==254)) return false;
        if ((a==100 && b>=64 && b<=127) || (a==198 && (b==18 || b==19))) return false;
        return !(a==192 && b==0 && (c==0 || c==2))
                && !(a==198 && b==51 && c==100) && !(a==203 && b==0 && c==113);
    }

    private static int port(String value) {
        if (!value.matches("[1-9][0-9]{0,4}") || Integer.parseInt(value)>65535)
            throw new IllegalArgumentException();
        return Integer.parseInt(value);
    }

    static final class Stats {
        final long direct,relay,other,udp,tcp;
        final boolean detailed,fast;
        final String route,probe;

        Stats() { this(false,false); }

        Stats(boolean detailed,boolean fast) {
            this.detailed=detailed;
            this.fast=fast;
            direct=relay=other=udp=tcp=0;
            route="待确认";
            probe="";
        }

        Stats(Stats previous,String[] parts) { this(previous,parts,null); }

        // Publish both lines atomically. The route describes actual payload
        // deltas, independent of the helper's preferred path for future video.
        Stats(Stats previous,String[] parts,String[] split) {
            direct=bytes(parts[1]);
            relay=bytes(parts[2]);
            other=bytes(parts[3]);
            detailed=previous.detailed;
            if (detailed!=(split!=null) || (detailed && split.length!=4 && split.length!=10))
                throw new IllegalArgumentException();
            // The optional suffix is numeric only. Never forward helper text.
            probe=detailed && split.length==10
                    ? "\nPAD_PROBE sent="+bytes(split[4])+" sendMaxMs="+bytes(split[5])
                      +" writeMaxMs="+bytes(split[6])+" errors="+bytes(split[7])
                      +" echoes="+bytes(split[8])+" echoMaxMs="+bytes(split[9])
                    : "";
            udp=detailed ? bytes(split[1]) : 0;
            tcp=detailed ? bytes(split[2]) : 0;
            if (detailed && (relay-udp!=tcp || udp<previous.udp || tcp<previous.tcp
                    || !("0".equals(split[3]) || "1".equals(split[3])))) throw new IllegalArgumentException();
            fast=detailed && "1".equals(split[3]);
            long d=direct-previous.direct, r=relay-previous.relay, o=other-previous.other;
            if (d<0 || r<0 || o<0) throw new IllegalArgumentException();
            if (d==0 && r==0 && o==0) route=previous.route;
            else if (o>0 && d==0 && r==0) route="其他";
            else if (d>0 && r==0 && o==0) route="直连";
            else if (r>0 && d==0 && o==0) {
                if (!detailed) route="中继";
                else if (udp==previous.udp) route="TCP 中继";
                else if (tcp==previous.tcp) route="UDP 中继";
                else route="UDP/TCP 中继";
            } else route="混合";
        }

        private static long bytes(String field) {
            if (!field.matches("0|[1-9][0-9]{0,18}")) throw new IllegalArgumentException();
            return Long.parseLong(field);
        }

        String line() {
            return "PAD_MESH direct="+direct+" relay="+relay+" other="+other
                    +(detailed ? "\nPAD_UDP udp="+udp+" tcp="+tcp+" fast="+(fast ? 1 : 0)+probe : "");
        }
    }

    private final AtomicBoolean closed=new AtomicBoolean();
    private final CountDownLatch prepared=new CountDownLatch(1), stop=new CountDownLatch(1);
    private final CountDownLatch finished=new CountDownLatch(1);
    private final Listener listener;
    private volatile Stats stats=new Stats();
    private volatile String discovery="";
    private volatile String failure="";
    private final long startedAt=System.nanoTime();
    private volatile String phase="准备私网";
    private volatile String policy="私网";
    // Set only by the stdout reader.
    private boolean ready;

    MeshSession(Listener listener) { this.listener=listener; }
    Stats stats() { return stats; }
    boolean fastVideo() { return stats.fast; }
    String discovery() { return discovery; }
    String policy() { return policy; }
    String failure() { return failure; }

    // Never use the form, confirmation text, helper output or an exception
    // message as a diagnostic. Only app-defined phases and failures are safe.
    String pairingStats() {
        long elapsed=TimeUnit.NANOSECONDS.toMillis(System.nanoTime()-startedAt);
        String problem=failure;
        return policy+" · "+phase+" · "+elapsed+" 毫秒"
                +(problem.isEmpty() ? "" : "\n配对提示 · "+problem)+"\n";
    }

    void start(File executable,File cache,Code code) {
        policy=code.selfHosted ? "自管中继自动选路" : code.auto443 ? "443 自动选路" : code.relay443 ? "443 中继" : "私网";
        new Thread(()->run(executable,cache,code),"TouchLab-Mesh").start();
    }

    private void run(File executable,File cache,Code code) {
        Process child=null;
        Thread reader=null;
        Path home=null;
        try {
            if (closed.get()) return;
            home=Files.createTempDirectory(cache.toPath(),"mesh-");
            ProcessBuilder launcher=new ProcessBuilder(executable.getAbsolutePath());
            launcher.directory(home.toFile());
            if (code.udp) launcher.environment().put("TOUCHLAB_PROBE_STATS","1");
            launcher.environment().put("HOME",home.toString());
            launcher.environment().put("TMPDIR",home.toString());
            launcher.redirectError(new File("/dev/null"));
            child=launcher.start();
            if (closed.get()) return;
            OutputStream stdin=child.getOutputStream();
            stdin.write(code.command.getBytes(StandardCharsets.US_ASCII));
            stdin.flush();
            phase="网络助手已启动，等待私网就绪";
            final Process running=child;
            String pairingKey=code.pairingKey;
            boolean auto443=code.auto443, udp=code.udp;
            reader=new Thread(()->read(running,pairingKey,auto443,udp),"TouchLab-Mesh-Status");
            reader.start();
            if (!prepared.await(code.startupSeconds(),TimeUnit.SECONDS)) fail("私网连接超时，请检查控制通道和 Mac 状态。");
            stop.await();
        } catch (IOException | RuntimeException e) {
            fail("无法启动私网，请核对安装包与设备架构。");
        } catch (InterruptedException e) {
            fail("私网连接已中止。");
        } finally {
            if (child!=null) terminate(child);
            if (reader!=null) {
                try { reader.join(500); }
                catch (InterruptedException interrupted) { Thread.currentThread().interrupt(); }
            }
            if (home!=null) {
                try { Files.deleteIfExists(home); } catch (IOException ignored) {}
            }
            finished.countDown();
        }
    }

    private void read(Process child,String key,boolean auto443,boolean udp) {
        try (BufferedReader in=new BufferedReader(new InputStreamReader(
                child.getInputStream(),StandardCharsets.US_ASCII))) {
            String line;
            boolean up=false;
            String[] pending=null;
            while ((line=in.readLine())!=null) {
                String[] fields=line.split(" ",-1);
                // The helper emits one final cumulative sample after STOP.
                if (pending!=null) {
                    if (!"UDPSTATS".equals(fields[0])) throw new IllegalArgumentException();
                    stats=new Stats(stats,pending,fields);
                    pending=null;
                } else if (fields.length==4 && fields[0].equals("STATS")) {
                    if (!udp) stats=new Stats(stats,fields);
                    else if (ready) pending=fields;
                    else throw new IllegalArgumentException();
                } else if (closed.get()) continue;
                else if (line.equals("UP") && !ready && !up) {
                    up=true;
                    phase="已接入私网，等待两端通道就绪";
                    listener.waiting();
                }
                // The optional sample describes discovery, not payload
                // routing. Never include an address or raw helper text.
                else if (auto443 && up && !ready && discovery.isEmpty()
                        && (line.equals("DISCOVERY 0 0") || line.equals("DISCOVERY 1 0")
                            || line.equals("DISCOVERY 1 1"))) {
                    discovery="PAD_DISCOVERY stun="+fields[1]+" public="+fields[2];
                }
                else if (udp && !ready && !discovery.isEmpty() && !stats.detailed
                        && (line.equals("UDP 0") || line.equals("UDP 1"))) {
                    stats=new Stats(true,line.equals("UDP 1"));
                }
                else if (fields.length==3 && fields[0].equals("READY") && !ready && (!udp || stats.detailed)) {
                    int control=port(fields[1]), video=port(fields[2]);
                    if (control==video) throw new IllegalArgumentException();
                    ready=true;
                    phase="两端通道已就绪，等待配对确认";
                    prepared.countDown();
                    listener.ready("TL1|127.0.0.1|"+control+"|"+key,video);
                } else if (fields.length==2 && fields[0].equals("ERROR")) {
                    fail(error(fields[1]));
                    return;
                } else throw new IllegalArgumentException();
            }
            fail("私网进程已退出，连接已断开。");
        } catch (IOException | RuntimeException e) {
            fail("私网通道异常，连接已断开。");
        }
    }

    // Only display our own text, even if a helper unexpectedly includes credentials.
    private static String error(String code) {
        switch (code) {
            case "invalid": return "私网配对码无效，请重新扫码。";
            case "unreachable": return "无法连接配对服务器，请检查平板网络及服务端口是否可达。";
            case "tls": return "无法建立 TLS 安全连接，请核对配对码和服务器证书后重新扫码。";
            case "control": return "已建立 TLS 连接，尚未确认私网就绪。请用新的配对码重试。";
            case "relaypending": return "已取得私网地址，中继尚未就绪。请检查网络后用新码重试。";
            case "topology": return "中继信息校验失败，已停止连接。请重新生成配对码。";
            case "handshaketimeout": return "连接握手超时，请检查两端网络，重新生成配对码后再试。";
            case "registration": return "私网注册失败，请核对控制通道和配对码有效期。";
            case "nopeer": return "私网未找到 Mac，请确认 Mac 仍在等待连接。";
            case "path": return "私网未能建立指定线路，请检查两端网络。";
            case "channel": return "私网数据通道无法建立，请重新配对。";
            case "io": return "私网通信失败，本次连接已结束。";
            default: return "私网连接失败，请核对配对码及两端网络。";
        }
    }

    private void fail(String message) {
        if (finish()) {
            failure=message;
            listener.failed(message);
        }
    }

    private boolean finish() {
        if (!closed.compareAndSet(false,true)) return false;
        prepared.countDown();
        stop.countDown();
        return true;
    }

    @Override public void close() { finish(); }
    boolean awaitClosed(long ms) throws InterruptedException {
        return finished.await(ms,TimeUnit.MILLISECONDS);
    }

    private static void terminate(Process child) {
        try (OutputStream stdin=child.getOutputStream()) {
            stdin.write("STOP\n".getBytes(StandardCharsets.US_ASCII));
            stdin.flush();
        } catch (IOException ignored) {}
        try {
            if (!child.waitFor(1200,TimeUnit.MILLISECONDS)) {
                child.destroy();
                if (!child.waitFor(400,TimeUnit.MILLISECONDS)) child.destroyForcibly();
            }
        } catch (InterruptedException e) {
            child.destroyForcibly();
            Thread.currentThread().interrupt();
        }
    }
}
