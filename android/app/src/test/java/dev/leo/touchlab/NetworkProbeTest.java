package dev.leo.touchlab;

import java.io.IOException;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.util.Arrays;
import java.util.concurrent.FutureTask;
import java.util.concurrent.TimeUnit;

/** Validate the test-only two-port challenge locally without Android or a server. */
public final class NetworkProbeTest {
    private static byte[] echo(DatagramSocket socket,int size,boolean corrupt) throws IOException {
        byte[] request=new byte[69];
        DatagramPacket in=new DatagramPacket(request,request.length);
        socket.receive(in);
        assert in.getLength()==68 && in.getAddress().isLoopbackAddress();
        byte[] response=Arrays.copyOf(request,size);
        if (corrupt) response[67]^=1;
        socket.send(new DatagramPacket(response,response.length,in.getSocketAddress()));
        return request;
    }

    private static void trial(int controlSize,int videoSize,boolean corrupt) throws Exception {
        boolean good=controlSize==68 && videoSize==1188 && !corrupt;
        InetAddress address=InetAddress.getByName("127.0.0.1");
        try (DatagramSocket control=new DatagramSocket(0,address);
             DatagramSocket video=new DatagramSocket(0,address)) {
            control.setSoTimeout(2500);
            video.setSoTimeout(2500);
            FutureTask<Void> server=new FutureTask<>(()->{
                byte[] previous=null;
                for (int i=0;i<(good ? 10 : 1);i++) {
                    byte[] a=echo(control,controlSize,false);
                    byte[] b=echo(video,videoSize,corrupt);
                    assert !Arrays.equals(a,b) && !Arrays.equals(previous,a);
                    previous=a;
                }
                return null;
            });
            new Thread(server,"loopback-echo").start();
            boolean passed=false;
            try {
                NetworkProbe.exchange((InetSocketAddress)control.getLocalSocketAddress(),
                        (InetSocketAddress)video.getLocalSocketAddress());
                passed=true;
            } catch (IOException invalid) {
                if (good) throw invalid;
            }
            server.get(3,TimeUnit.SECONDS);
            assert passed==good;
        }
    }

    public static void main(String[] args) throws Exception {
        trial(68,1188,false);
        trial(69,1188,false);
        trial(68,1187,false);
        trial(68,1189,false);
        trial(68,1188,true);
        System.out.println("PASS   独立双通道回环十轮、回执长度及随机前缀校验");
    }
}
