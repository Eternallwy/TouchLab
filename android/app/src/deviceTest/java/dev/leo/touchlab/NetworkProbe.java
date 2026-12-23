package dev.leo.touchlab;

import java.io.File;
import java.io.IOException;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetSocketAddress;
import java.security.SecureRandom;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/** Instrumentation-only echo trial. No preview, desktop commands or application traffic. */
final class NetworkProbe implements MeshSession.Listener {
    private final CountDownLatch ready=new CountDownLatch(1);
    private String local;
    private int videoPort;

    @Override public void waiting() {}
    @Override public void failed(String reason) { ready.countDown(); }
    @Override public void ready(String invite,int video) {
        local=invite;
        videoPort=video;
        ready.countDown();
    }

    void run(MeshSession mesh, File executable, File cache, String invitation) throws Exception {
        if (!MeshSession.isRemoteCode(invitation)) throw new IllegalArgumentException();
        MeshSession.Code code=new MeshSession.Code(invitation);
        mesh.start(executable,cache,code);
        try {
            if (!ready.await(code.startupSeconds()+3,TimeUnit.SECONDS) || local==null) throw new IOException();
            InetSocketAddress control=new LiveWire.Invite(local).peer;
            if (!control.getAddress().isLoopbackAddress()) throw new IOException();
            // The Mac may finish its independent route check after our READY.
            Thread.sleep(800);
            exchange(control,new InetSocketAddress(control.getAddress(),videoPort));
        } finally {
            mesh.close();
        }
    }

    static void exchange(InetSocketAddress commands,InetSocketAddress images) throws IOException {
        if (!commands.getAddress().isLoopbackAddress() || !images.getAddress().isLoopbackAddress()
                || commands.equals(images)) throw new IllegalArgumentException();
        SecureRandom random=new SecureRandom();
        byte[] first=new byte[68], second=new byte[68];
        try (DatagramSocket control=new DatagramSocket(0,commands.getAddress());
             DatagramSocket video=new DatagramSocket(0,images.getAddress())) {
            control.connect(commands);
            video.connect(images);
            control.setSoTimeout(3000);
            video.setSoTimeout(3000);
            for (int i=0;i<10;i++) {
                random.nextBytes(first);
                random.nextBytes(second);
                control.send(new DatagramPacket(first,first.length,commands));
                video.send(new DatagramPacket(second,second.length,images));
                verify(control,first,68);
                verify(video,second,1188);
            }
        }
    }

    private static void verify(DatagramSocket socket,byte[] challenge,int expected) throws IOException {
        // Allow one extra byte so an oversized packet cannot pass after truncation.
        byte[] bytes=new byte[expected+1];
        DatagramPacket reply=new DatagramPacket(bytes,bytes.length);
        socket.receive(reply);
        if (reply.getLength()!=expected || !socket.getRemoteSocketAddress().equals(reply.getSocketAddress()))
            throw new IOException();
        for (int i=0;i<challenge.length;i++) if (bytes[i]!=challenge[i]) throw new IOException();
    }
}
