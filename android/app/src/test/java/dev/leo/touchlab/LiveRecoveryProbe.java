package dev.leo.touchlab;

import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetSocketAddress;
import java.net.SocketAddress;
import java.util.Arrays;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;
import static dev.leo.touchlab.LiveWire.*;

/** Real JVM and Swift endpoints, preview only. Lose one receipt and one release. */
final class LiveRecoveryProbe {
    static void run(String code) throws Exception {
        Invite host = new Invite(code);
        if (!host.peer.getAddress().isLoopbackAddress()) throw new AssertionError();
        LiveWire wire = new LiveWire(host);
        LinkedBlockingQueue<Float> results = new LinkedBlockingQueue<>();
        try (DatagramSocket link = new DatagramSocket(new InetSocketAddress(host.peer.getAddress(),0));
             DatagramSocket video = new DatagramSocket(new InetSocketAddress(host.peer.getAddress(),0))) {
            LiveClient client = new LiveClient((state,info,rtt,live,progress) -> {
                if (live) throw new AssertionError("仅限预演");
                if (info.equals(LiveClient.RECOVERED)) results.add(progress);
            },video.getLocalPort(),true);
            link.setSoTimeout(3000);
            client.connect(code.replace("|"+host.peer.getPort()+"|","|"+link.getLocalPort()+"|"));
            SocketAddress pad=null;
            int started=0, finished=0;
            byte[] late=null;
            long next=0, release=0, deadline=System.nanoTime()+TimeUnit.SECONDS.toNanos(12);
            try {
                while (System.nanoTime()<deadline) {
                    DatagramPacket d = new DatagramPacket(new byte[POINTER_SIZE],POINTER_SIZE);
                    link.receive(d);
                    Frame f = wire.open(d.getData(),d.getLength());
                    if (f==null) throw new AssertionError("回环包格式");
                    boolean fromMac = d.getSocketAddress().equals(host.peer);
                    if (!fromMac && pad==null) pad=d.getSocketAddress();
                    if (!fromMac && !d.getSocketAddress().equals(pad)) throw new AssertionError();
                    if (fromMac && f.stroke==1 && f.type==FINISHED) continue;
                    if (!fromMac && f.stroke==2 && f.type==END) {
                        late=Arrays.copyOf(d.getData(),d.getLength());
                        continue;
                    }
                    d.setSocketAddress(fromMac ? pad : host.peer);
                    link.send(d);
                    if (fromMac && f.type==READY_SEALED && late!=null) {
                        link.send(new DatagramPacket(late,late.length,host.peer));
                        late=null;
                    }
                    if (f.type==BYE) break;
                    Float result=results.poll();
                    if (result!=null) {
                        if (result!=(++finished==1 ? LiveClient.RESOLVED_END : LiveClient.SEALED_END))
                            throw new AssertionError("恢复结果错误");
                        next=System.nanoTime()+TimeUnit.MILLISECONDS.toNanos(50);
                    }
                    long now=System.nanoTime();
                    if (started==finished && now>=next && client.acceptsDown(0)) {
                        if (finished==2) { client.close(); continue; }
                        started++;
                        client.motion(LiveClient.BEGIN,1,0);
                        client.motion(LiveClient.UPDATE,1,.25f);
                        release=now+TimeUnit.MILLISECONDS.toNanos(100);
                    } else if (release!=0 && now>=release) {
                        client.motion(END,1,.86f);
                        release=0;
                    }
                }
                if (finished!=2 || late!=null || !client.connectionReport().contains("完成 1 次，中止 1 次，未确认 0 次"))
                    throw new AssertionError("查询未收敛");
                System.out.println("PASS   Mac 与 JVM 回环，丢失全部完成回执、封存后迟到的 END，分别确认完成和中止");
            } finally { client.close(); }
        }
    }
}
