package dev.leo.touchlab;

import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetSocketAddress;
import java.net.SocketAddress;
import java.nio.ByteBuffer;
import java.security.SecureRandom;
import java.util.Arrays;
import java.util.Random;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;
import javax.crypto.Cipher;
import javax.crypto.spec.GCMParameterSpec;

import static dev.leo.touchlab.VideoWire.*;

/** Synthetic, authenticated datagrams only. No display access, codec or live commands. */
public final class VideoClientTest implements VideoClient.Listener {
    private static final String TEST = "TL1|127.0.0.1|32323|00112233445566778899aabbccddeeff";
    private static final long CLIENT = 12345L;
    private static final byte[] SMALL = {0,0,0,1,65,31};
    private final LiveWire.Invite invite;
    private final VideoWire wire;
    private final SecureRandom random = new SecureRandom();
    private final LinkedBlockingQueue<String> events = new LinkedBlockingQueue<>();
    private byte[] frame;
    private int lastStamp;

    VideoClientTest() throws Exception {
        invite = new LiveWire.Invite(TEST);
        wire = new VideoWire(invite,CLIENT);
    }

    private static void check(boolean ok, String message) {
        if (!ok) throw new AssertionError(message);
    }

    @Override public void onFrame(byte[] bytes, boolean key, int w, int h, int epoch, int number, int sentMs) {
        lastStamp = sentMs;
        frame = bytes;
        events.add("F"+epoch+"/"+number+(key ? "K" : "P"));
    }

    @Override public void onStatus(int state, int display, int count, int epoch) {
        events.add("S"+epoch+"/"+state+"/"+display+"/"+count);
    }

    private void expect(String expected) throws Exception {
        String result = events.poll(2,TimeUnit.SECONDS);
        check(expected.equals(result),"expected " + expected + " got " + result);
    }

    private byte[] seal(byte[] clear) throws Exception {
        byte[] nonce = new byte[12];
        random.nextBytes(nonce);
        Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
        c.init(Cipher.ENCRYPT_MODE,invite.key,new GCMParameterSpec(128,nonce));
        return ByteBuffer.allocate(28+clear.length).put(nonce).put(c.doFinal(clear)).array();
    }

    private Packet read(byte[] clear) throws Exception {
        byte[] box = seal(clear);
        return wire.open(box,box.length);
    }

    private byte[] part(int epoch, int number, int flags, int index, byte[] data) {
        int count = (data.length+CHUNK-1)/CHUNK;
        boolean parity = (flags & PARITY) != 0;
        int size = parity ? CHUNK : Math.min(CHUNK,data.length-index*CHUNK);
        byte[] result = ByteBuffer.allocate(HEADER+size).putInt(0x544c5631).putLong(CLIENT)
                .putInt(epoch).putInt(number).putInt(data.length).putShort((short)index).putShort((short)count)
                .putShort((short)1440).putShort((short)900).put((byte)flags).put((byte)(epoch==3 ? 1:0))
                .put((byte)2).put((byte)0).putInt(9001).array();
        if (parity) {
            for (int i=index*CHUNK;i<Math.min(data.length,(index+8)*CHUNK);i++) result[HEADER+i%CHUNK] ^= data[i];
        } else System.arraycopy(data,index*CHUNK,result,HEADER,size);
        return result;
    }

    private byte[] status(int epoch, int display, int displays, int ack) {
        return ByteBuffer.allocate(HEADER).putInt(0x544c5631).putLong(CLIENT).putInt(epoch)
                .putLong(0).putLong(0).put((byte)(displays>0 ? 5 : 4)).put((byte)display)
                .put((byte)displays).put((byte)0).putInt(ack).array();
    }

    private void format() throws Exception {
        byte[] box = seal(part(1,1,IDR,0,new byte[CHUNK]));
        check(box.length == MAX_PACKET && wire.open(box,box.length) != null,"full fragment");
        check(wire.open(box,box.length-1)==null && wire.open(box,box.length+1)==null,"wire size");
        box[40] ^= 1;
        check(wire.open(box,box.length)==null,"tag");
        check(read(status(1,0,0,1))!=null && read(status(1,2,2,1))==null,"display bounds");
        check(read(status(1,0,17,1))==null && read(status(0,0,1,1))==null,"bounds");
        check(read(part(1,1,IDR|PARITY,0,SMALL))==null,"singleton parity");
        check(read(part(1,1,PARITY,1,new byte[CHUNK*3]))==null,"unaligned parity");
        check(read(part(1,1,IDR,0,new byte[MAX_FRAME+1]))==null,"frame size cap");
        byte[] clear = part(1,1,IDR,0,SMALL);
        for (int offset : new int[]{0,4,12,16,23,25,27,32,34,35}) {
            byte[] bad = clear.clone();
            bad[offset] ^= (byte)255;
            check(read(bad)==null,"packet field " + offset);
        }
        check(read(Arrays.copyOf(clear,clear.length-1))==null,"final chunk size");
        check(read(Arrays.copyOf(status(1,0,1,1),HEADER+1))==null,"status size");
    }

    private void reorder() throws Exception {
        VideoReorder queue = new VideoReorder(this);
        queue.reset(2);
        byte[] source = new byte[9*CHUNK+31];
        new Random(41).nextBytes(source);
        for (int i : new int[]{8,0}) queue.receive(read(part(2,1,IDR|PARITY,i,source)),0);
        for (int i : new int[]{5,2,3,2,8,1,6,7,0}) queue.receive(read(part(2,1,IDR,i,source)),50);
        expect("F2/1K");
        check(Arrays.equals(frame,source) && queue.recovered==2,"XOR full chunk and padded tail");
        check(queue.stationaryAt(2,1) && !queue.stationaryAt(3,1) && !queue.stationaryAt(2,2),
                "optional refresh is tied to the last frame on this display");
        queue.receive(read(part(2,1,IDR,0,source)),51);
        queue.receive(read(part(2,3,0,0,SMALL)),52);
        check(events.isEmpty(),"no replay or future frame");
        queue.receive(read(part(2,2,0,0,SMALL)),53);
        expect("F2/2P");
        expect("F2/3P");
        queue.receive(read(part(2,4,0,0,source)),54);
        check(!queue.stationaryAt(2,3),"pending fragments suppress optional refresh");
        queue.receive(read(part(2,5,0,0,SMALL)),60);
        queue.expire(95);
        check(queue.needKey && queue.lost==2 && queue.lastCompleted==3,"gap invalidates P frames");
        check(!queue.stationaryAt(2,3),"lost references require a real IDR");
        queue.receive(read(part(2,4,IDR,0,SMALL)),96);
        queue.receive(read(part(2,6,0,0,SMALL)),97);
        queue.receive(read(part(2,9,IDR,0,SMALL)),98);
        expect("F2/9K");
        check(!queue.needKey && queue.lost==5,"fresh key jumps missing range");
        queue.reset(2);
        queue.receive(read(part(2,9,IDR,0,SMALL)),99);
        queue.receive(read(part(2,10,0,0,SMALL)),100);
        queue.reset(3);
        queue.receive(read(part(2,11,IDR,0,SMALL)),101);
        queue.receive(read(part(3,1,IDR,0,SMALL)),102);
        expect("F3/1K");
        check(events.isEmpty(),"no stale epoch after reset");
    }

    private void delayedFragments() throws Exception {
        VideoReorder q = new VideoReorder(this);
        q.reset(2);
        check(q.wantsKey(0),"new session");
        q.receive(read(part(2,1,IDR,0,SMALL)),0);
        expect("F2/1K");

        // A complete P behind a sequence gap prompts an early IDR request,
        // but late arrival of the predecessor still unlocks both frames.
        q.receive(read(part(2,3,0,0,SMALL)),10);
        check(!q.wantsKey(29) && q.wantsKey(30) && !q.needKey,"soft gap request");
        q.receive(read(part(2,2,0,0,SMALL)),36);
        expect("F2/2P");
        expect("F2/3P");
        check(!q.wantsKey(37) && q.lost==0,"recovered before IDR");

        byte[] source = new byte[3*CHUNK+127];
        new Random(42).nextBytes(source);
        q.receive(read(part(2,4,0,0,source)),40);
        q.receive(read(part(2,4,0,2,source)),60);
        q.receive(read(part(2,5,0,0,SMALL)),64);
        q.receive(read(part(2,4,0,1,source)),77);
        q.expire(81);
        check(!q.wantsKey(81) && events.isEmpty(),"paced train still progressing");
        q.receive(read(part(2,4,PARITY,0,source)),92);
        expect("F2/4P");
        expect("F2/5P");
        check(q.recovered==1 && q.lastCompleted==5 && !q.needKey,"delayed parity rescued the reference");

        // A final picture with no successor may have a delayed tail. A soft
        // request during the grace period must not invalidate it.
        byte[] tail = new byte[CHUNK+7];
        new Random(43).nextBytes(tail);
        q.receive(read(part(2,6,0,0,tail)),100);
        q.expire(140);
        check(q.wantsKey(140) && !q.needKey,"stalled tail gets early refresh");
        q.receive(read(part(2,6,0,1,tail)),167);
        expect("F2/6P");
        check(Arrays.equals(frame,tail) && q.lost==0,"late picture intact");

        q.receive(read(part(2,7,0,0,source)),180);
        q.receive(read(part(2,8,0,0,SMALL)),198);
        q.receive(read(part(2,7,0,0,source)),218);
        check(q.wantsKey(218),"duplicate cannot hide a real gap");
        q.expire(220);
        check(q.needKey && q.lost==2 && events.isEmpty(),"stalled frame and dependents expire");

        q.receive(read(part(2,9,IDR,0,source)),230);
        check(!q.wantsKey(232),"in-flight IDR suppresses redundant requests");
        q.receive(read(part(2,9,IDR,1,source)),312);
        q.receive(read(part(2,9,IDR,2,source)),365);
        q.expire(371);
        q.receive(read(part(2,9,IDR,3,source)),379);
        expect("F2/9K");
        check(Arrays.equals(frame,source) && q.reorderReport().contains("宽限补齐 3 帧"),"paced keyframe");

        // Hard caps still apply to genuine progress, including frames being
        // held behind a gap. A new epoch can never complete an old picture.
        q.receive(read(part(2,10,0,0,source)),380);
        q.receive(read(part(2,10,0,1,source)),463);
        q.receive(read(part(2,10,PARITY,0,source)),498);
        q.receive(read(part(2,10,0,2,source)),500);
        check(q.needKey && q.lost==3 && events.isEmpty(),"solitary P hard deadline");
        q.receive(read(part(2,11,IDR,0,source)),500);
        q.receive(read(part(2,11,IDR,1,source)),638);
        q.receive(read(part(2,11,IDR,2,source)),651);
        q.receive(read(part(2,11,IDR,3,source)),660);
        check(q.wantsKey(660) && q.lost==4 && events.isEmpty(),"IDR hard deadline");
        q.receive(read(part(2,12,IDR,0,tail)),680);
        q.reset(3);
        q.receive(read(part(2,12,IDR,1,tail)),700);
        check(q.wantsKey(700) && events.isEmpty(),"stale tail after display change");

        // Both the last fragment and its repair can trail two newer P frames.
        q.receive(read(part(3,1,IDR,0,SMALL)),710);
        expect("F3/1K");
        q.receive(read(part(3,2,0,0,tail)),720);
        q.receive(read(part(3,3,0,0,SMALL)),737);
        q.receive(read(part(3,4,0,0,SMALL)),754);
        q.expire(761);
        check(q.wantsKey(761) && !q.needKey,"request and preserve the one-hole chain");
        q.receive(read(part(3,2,PARITY,0,tail)),769);
        expect("F3/2P");
        expect("F3/3P");
        expect("F3/4P");
        check(q.recovered==2 && q.lost==4 && !q.wantsKey(770),"repair unlocks two successors");
    }

    private void largeKeyframes() throws Exception {
        byte[] data = new byte[341*1024];
        new Random(101).nextBytes(data);
        int count = (data.length+CHUNK-1)/CHUNK;
        for (boolean fast : new boolean[]{true,false}) {
            VideoReorder q = new VideoReorder(this,true,()->fast);
            q.reset(2);
            for (int i=0;i<count-1;i++) {
                if (i!=2 && i!=3 && i!=10 && i!=63 && i!=64 && i!=190)
                    q.receive(read(part(2,1,IDR,i,data)),i);
                if (i==7 || i==15) q.receive(read(part(2,1,IDR|PARITY,i-7,data)),i);
                if (i==18) check(q.missing(i)==null,"give FEC and reordering a head start");
                check(!q.wantsKey(i),"do not restart a paced large IDR");
            }
            int t = count;
            VideoReorder.Missing a = q.missing(t);
            check(a.epoch==2 && a.frame==1 && a.base==0 && a.mask==((1L<<3)|(1L<<63)),
                    "bit 63, leave one gap to parity and skip FEC-recovered data");
            q.requested(a,t);
            check(q.missing(t+19)==null,"20 ms request spacing");
            VideoReorder.Missing b = q.missing(t+20);
            check(b.base==64 && b.mask==1,"rotate to the next 64-fragment block");
            q.requested(b,t+20);
            VideoReorder.Missing c = q.missing(t+40);
            check(c.base==128 && c.mask==(1L<<62),"sparse block bit order");
            q.requested(c,t+40);
            for (int i : new int[]{190,64,63,3}) q.receive(read(part(2,1,IDR,i,data)),t+50);
            check(q.missing(t+79)==null,"don't chase unsent tail");
            VideoReorder.Missing tail = q.missing(t+80);
            check(tail.base==256 && tail.mask==(1L<<(count-1-256)),"last short fragment after quiet");
            q.requested(tail,t+80);
            check(q.missing(t+160)==null && q.missing(t+180).mask==tail.mask,"bounded retry");
            q.receive(read(part(2,1,IDR,count-1,data)),t+240);
            expect("F2/1K");
            check(Arrays.equals(data,frame) && q.recovered==2 && q.lost==0 && q.missing(t+241)==null,
                    "large IDR reconstructed exactly once");
            check(q.reorderReport().contains("关键帧补片请求 4 次，共 5 片。"),"count only sent repairs");
            q.receive(read(part(2,2,0,64,data)),t+260);
            check(q.missing(t+300)==null,"predicted pictures are never requested");
        }

        VideoReorder q = new VideoReorder(this,true,()->true);
        q.reset(2);
        q.receive(read(part(2,1,IDR,118,data)),0);
        VideoReorder.Missing first = q.missing(20);
        check(first.base==0 && first.mask==0xffffL,"cap a burst of missing fragments at 16");
        q.requested(first,20);
        VideoReorder.Missing second = q.missing(40);
        check(second.base==64 && second.mask==0xffffL,"no starvation behind a large earlier gap");
        q.requested(second,40);
        check(q.missing(60).base==0,"a mid-frame pause must not request future blocks");
        q.reset(3);
        q.receive(read(part(2,1,IDR,101,data)),70);
        check(q.missing(120)==null,"no repairs from an old epoch");
        q.receive(read(part(3,1,IDR,0,data)),150);
        q.receive(read(part(3,1,IDR,0,data)),450);
        q.expire(549);
        check(q.lost==0 && !q.wantsKey(549),"large IDR inactivity grace");
        q.expire(550);
        check(q.lost==1 && q.missing(550)==null && q.wantsKey(550),"duplicates cannot extend 400 ms");
        for (int i=0;i<4;i++) q.receive(read(part(3,2,IDR,i,data)),600+i*300);
        check(q.missing(1549)!=null && q.missing(1550)==null,"allow time for final repairs to arrive");
        q.expire(1699);
        check(q.lost==1 && !q.wantsKey(1699),"progress extends to the hard limit");
        q.receive(read(part(3,2,IDR,4,data)),1700);
        check(q.lost==2 && q.missing(1700)==null && q.wantsKey(1700),"hard deadline at 1100 ms");
        VideoReorder local = new VideoReorder(this);
        local.reset(2);
        local.receive(read(part(2,1,IDR,100,data)),0);
        check(local.missing(40)==null && local.wantsKey(40),"local path unchanged");
        q.reset(4);
        q.receive(read(part(4,1,IDR,31,new byte[32*CHUNK])),0);
        check(q.missing(40)==null && q.wantsKey(40),"small IDR unchanged");
        q.reset(5);
        for (int base=0;base<96;base+=24) {
            for (int round=0;round<8;round++) for (int group=0;group<3;group++) {
                int index = base+group*GROUP+round;
                int tick = base+3*round+group;
                q.receive(read(part(5,1,IDR,index,data)),tick);
                check(q.missing(tick)==null,"interleaved groups must not look like missing data");
            }
        }
    }

    // The 289596-byte wire train has 217 data fragments and 27 parity
    // fragments. Match VideoWire.swift's short lanes and final singleton.
    private void pacedKeyframes() throws Exception {
        byte[] data = new byte[289596-217*MIN_PACKET-27*MAX_PACKET];
        new Random(44).nextBytes(data);
        int[] order = new int[244];
        int n = 0;
        for (int base=0;base<217;) {
            int groups = (217-base+GROUP-1)/GROUP;
            int lanes = groups==4 ? 2 : Math.min(groups,3);
            for (int round=0;round<GROUP;round++) for (int lane=0;lane<lanes;lane++) {
                int first = base+lane*GROUP;
                int offset = round-GROUP+Math.min(GROUP,217-first);
                if (offset>=0) order[n++] = first+offset;
            }
            for (int lane=0;lane<lanes;lane++) {
                int first = base+lane*GROUP;
                if (first+1<217) order[n++] = ~first;
            }
            base += lanes*GROUP;
        }
        check(n==244 && order[n-2]==216,"singleton closes the last data stripe");
        boolean[] fast = {true};
        for (boolean loss : new boolean[]{false,true}) {
            VideoReorder q = new VideoReorder(this,true,()->fast[0]);
            q.reset(2);
            int[] replies = new int[217];
            int packet = 0, asks = 0;
            for (int t=0;t<=840;t++) {
                fast[0] = t<340 || t>=560;
                // Delayed burst, then resume the same train on the other path.
                if (t<310 || t>=435) while (packet<n && packet*700/n<=t) {
                    int i = order[packet++];
                    if (loss && ((packet>=28 && packet<=33) || i==216)) continue;
                    q.receive(read(part(2,1,i<0 ? IDR|PARITY : IDR,i<0 ? ~i : i,data)),t);
                }
                for (int i=0;i<217;i++) if (replies[i]==t && t>0)
                    q.receive(read(part(2,1,IDR,i,data)),t);
                q.expire(t);
                check(t==0 || !q.wantsKey(t),"do not restart the paced IDR");
                VideoReorder.Missing request = q.missing(t);
                if (request==null) continue;
                check(loss,"delay-only train must never generate a NACK");
                for (long bits=request.mask;bits!=0;bits&=bits-1) {
                    int i = request.base+Long.numberOfTrailingZeros(bits);
                    check((i==25 || i==33 || i==41 || (i==216 && t>=700)) && replies[i]==0,
                            "ask once for actual holes, after first send and parity");
                    replies[i] = Math.max(700,t)+35;
                    asks++;
                }
                q.requested(request,t);
            }
            expect("F2/1K");
            check(q.delivered==1 && q.lost==0 && Arrays.equals(frame,data)
                    && asks==(loss ? 4 : 0),"burst plus tail repaired in flight");
        }

        VideoReorder q = new VideoReorder(this,true);
        q.reset(2);
        q.receive(read(part(2,1,IDR,216,data)),0);
        int parts = 0;
        for (int t=20;t<400;t+=20) {
            VideoReorder.Missing request = q.missing(t);
            if (request==null) continue;
            q.requested(request,t);
            parts += Long.bitCount(request.mask);
        }
        check(parts==96,"one stalled IDR cannot exceed the sender's repair budget");
        q.reset(3);
        for (int i=0;i<217;i++) if (i!=20) q.receive(read(part(3,1,IDR,i,data)),0);
        for (int t : new int[]{20,120}) {
            VideoReorder.Missing request = q.missing(t);
            check(request!=null && request.mask==(1L<<20),"repair and one retry");
            q.requested(request,t);
        }
        check(q.missing(220)==null,"no third request for the same hole");
    }

    private void predictionRepairs() throws Exception {
        boolean[] fast = {true};
        VideoReorder q = new VideoReorder(this,true,()->fast[0]);
        q.reset(2);
        q.receive(read(part(2,1,IDR,0,SMALL)),0);
        expect("F2/1K");
        q.receive(read(part(2,3,0,0,SMALL)),20);
        check(q.missing(23)==null,"let ordinary reordering win");
        VideoReorder.Missing whole = q.missing(24);
        check(whole.frame==2 && whole.base==0 && whole.mask==255,"unknown frame size uses the entire mask");
        q.requested(whole,24);
        q.receive(read(part(2,4,0,0,SMALL)),40);
        q.expire(66);
        check(q.missing(66)==null && !q.wantsKey(66) && events.isEmpty(),"one attempt keeps successors queued");
        q.receive(read(part(2,2,0,0,SMALL)),67);
        for (int i=2;i<=4;i++) expect("F2/"+i+"P");
        check(!q.needKey && q.lost==0 && q.lastCompleted==4,"repaired P releases the whole chain");

        byte[] data = new byte[GROUP*CHUNK];
        new Random(3).nextBytes(data);
        for (int i=0;i<GROUP;i++) if (i!=2 && i!=7) q.receive(read(part(2,5,0,i,data)),70);
        q.receive(read(part(2,5,PARITY,0,data)),71);
        check(q.missing(88)==null,"no P repair without a successor");
        q.receive(read(part(2,6,0,0,SMALL)),89);
        VideoReorder.Missing partial = q.missing(93);
        check(partial.frame==5 && partial.mask==128,"leave one hole to parity");
        q.requested(partial,93);
        fast[0] = false;
        q.receive(read(part(2,5,0,7,data)),126);
        expect("F2/5P");
        expect("F2/6P");
        check(q.recovered==1 && q.reorderReport().contains("预测帧补片请求 2 次，其中整帧 1 次，请求后补齐 2 帧。")
                && q.reorderReport().contains("关键帧补片请求 0 次，共 0 片。"),"separate P and IDR reports");

        q.receive(read(part(2,8,0,0,SMALL)),140);
        check(q.missing(144)==null,"no prediction repair on ordered transport");
        fast[0] = true;
        q.requested(q.missing(144),144);
        q.expire(233);
        check(!q.wantsKey(233) && q.lost==0,"bounded wait for older senders");
        q.expire(234);
        check(q.needKey && q.wantsKey(234) && q.lost==2,"missing answer falls back to IDR");
        q.receive(read(part(2,7,0,0,SMALL)),235);
        check(events.isEmpty() && q.missing(235)==null,"late repair cannot revive a discarded prediction");
        q.receive(read(part(2,9,IDR,0,SMALL)),236);
        expect("F2/9K");
        q.receive(read(part(2,10,0,0,new byte[CHUNK*33])),237);
        q.receive(read(part(2,11,0,0,SMALL)),238);
        check(q.missing(244)==null,"no repair for oversized predictions");
        q.reset(3);
        q.receive(read(part(3,1,IDR,0,SMALL)),250);
        expect("F3/1K");
        q.receive(read(part(3,2,0,0,data)),260);
        q.receive(read(part(3,3,0,0,SMALL)),285);
        VideoReorder.Missing many = q.missing(290);
        check(many.mask==254,"request only the missing fragments");
        q.requested(many,290);
        q.expire(369);
        check(!q.wantsKey(369) && !q.needKey,"in-flight repair gets one bounded round trip");
        q.expire(370);
        check(q.wantsKey(370) && q.needKey && q.reorderReport().contains("补片超时 2 次"),
                "partial P never outlives its 110 ms repair deadline");
        q.receive(read(part(3,4,IDR,0,SMALL)),371);
        expect("F3/4K");
        q.receive(read(part(3,6,0,0,SMALL)),372);
        q.requested(q.missing(376),376);
        q.reset(4);
        q.receive(read(part(3,5,0,0,SMALL)),380);
        check(q.wantsKey(380) && q.missing(380)==null && events.isEmpty(),"display switch retires all repairs");

        int baseline = q.lost;
        q.receive(read(part(4,1,IDR,0,SMALL)),400);
        expect("F4/1K");
        q.receive(read(part(4,4,0,0,SMALL)),410);
        q.requested(q.missing(414),414);
        q.receive(read(part(4,2,0,0,SMALL)),432);
        expect("F4/2P");
        check(!q.wantsKey(432) && q.missing(432)==null,"respect sender spacing across two holes");
        VideoReorder.Missing next = q.missing(434);
        check(next.frame==3 && next.mask==255,"advance once to the next gap");
        q.requested(next,434);
        q.receive(read(part(4,3,0,0,SMALL)),461);
        expect("F4/3P");
        expect("F4/4P");
        check(q.lost==baseline && q.lastCompleted==4 && !q.needKey,"two repaired references keep the chain");
    }

    private void swipeRecovery() throws Exception {
        VideoReorder q = new VideoReorder(this,true,()->true);
        q.reset(2);
        q.receive(read(part(2,1,IDR,0,SMALL)),0);
        expect("F2/1K");
        byte[] data = new byte[32*CHUNK-19];
        new Random(72).nextBytes(data);
        for (int i=0;i<32;i++) if (i!=1 && i!=7 && i!=25 && i!=31)
            q.receive(read(part(2,2,0,i,data)),20+i);
        for (int i:new int[]{0,24}) q.receive(read(part(2,2,PARITY,i,data)),54);
        q.receive(read(part(2,3,0,0,SMALL)),60);
        VideoReorder.Missing m=q.missing(64);
        check(m.frame==2 && m.base==0 && m.mask==((1L<<31)|(1L<<7)),"one XOR spare per group");
        q.requested(m,64);
        q.receive(read(part(2,2,0,31,data)),126);
        check(q.missing(127)==null && !q.wantsKey(127),"no duplicate or speculative refresh");
        q.receive(read(part(2,2,0,7,data)),128);
        expect("F2/2P"); expect("F2/3P");
        check(q.recovered==2 && q.lost==0 && q.reorderReport().contains("跨组补片 1 次"),
                "a delayed multi-group repair preserves the chain");

        // A new burst after a broken reference must not consume the reorder
        // window or count every partial successor as another independent timeout.
        q.receive(read(part(2,4,0,0,data)),150);
        q.receive(read(part(2,5,0,0,data)),157);
        q.receive(read(part(2,6,0,0,SMALL)),159);
        check(q.missing(161)==null,"never request more than eight fragments");
        q.expire(190);
        for (int i=7;i<=18;i++) {
            q.receive(read(part(2,i,0,0,data)),190+i);
            q.receive(read(part(2,i,0,1,data)),190+i);
        }
        check(q.needKey && q.lastCompleted==3 && q.lost==15 && q.wantsKey(209)
                && q.reorderReport().contains("预测帧 1 次，关键帧 0 次。窗口挤出 0 次")
                && q.reorderReport().contains("依赖失效 14 帧"),"one timeout, fourteen dependents");
        q.receive(read(part(2,20,0,0,SMALL)),210);
        q.receive(read(part(2,19,IDR,0,SMALL)),217);
        expect("F2/19K"); expect("F2/20P");
        check(!q.needKey && q.lost==15 && events.isEmpty(),"preserve reordered IDR and successor");
    }

    private void missingKeyRecovery() throws Exception {
        VideoReorder q = new VideoReorder(this,true,()->true);
        byte[] key = new byte[CHUNK+13];
        for (int epoch=2;epoch<=3;epoch++) {
            q.reset(epoch);
            q.receive(read(part(epoch,1,IDR,0,SMALL)),0);
            expect("F"+epoch+"/1K");
            q.receive(read(part(epoch,3,0,0,SMALL)),20);
            VideoReorder.Missing hole = q.missing(24);
            check(hole.frame==2 && hole.mask==0xff,"unknown predecessor");
            q.requested(hole,24);
            // The successor is already 40 ms old. A missing predecessor
            // can turn out to be an IDR during the 90 ms repair window.
            q.receive(read(part(epoch,2,IDR,0,key)),epoch==2 ? 113 : 114);
            q.receive(read(part(epoch,2,IDR,1,key)),125);
            if (epoch==2) {
                expect("F2/2K"); expect("F2/3P");
                check(!q.needKey && q.lost==0 && q.lastKeyFrame==2,
                        "the IDR takes its own deadline when its first part arrives in time");
            } else {
                check(q.needKey && q.lost==2 && events.isEmpty(),"never revive an expired reference");
            }
        }
    }

    private void relayKeyframes() throws Exception {
        // Twenty-four authenticated data fragments in the Mac's striped order.
        // A relay can deliver a batch per 100 ms even though local UDP is fast.
        byte[] source=new byte[3*GROUP*CHUNK-93];
        new Random(59).nextBytes(source);
        for (int last : new int[]{700,749,750}) {
            VideoReorder q=new VideoReorder(this,true);
            q.reset(2);
            for (int i=0;i<GROUP;i++) {
                int t=i==GROUP-1 ? last : (i==GROUP-2 && last>700 ? 620 : i*100);
                for (int g=0;g<3;g++) q.receive(read(part(2,1,IDR,g*GROUP+i,source)),t);
                if (i<GROUP-1) {
                    q.expire(t+99);
                    check(q.lastCompleted==0 && !q.wantsKey(t+99) && q.lost==0 && events.isEmpty(),
                            "in-flight TL4 IDR cannot be acknowledged or retriggered");
                }
            }
            if (last<750) {
                expect("F2/1K");
                check(q.lastCompleted==1 && Arrays.equals(frame,source) && !q.needKey && q.lost==0,
                        "only the complete TL4 IDR is acknowledged");
            } else check(q.lastCompleted==0 && q.wantsKey(last) && q.lost==1 && events.isEmpty(),
                    "continuous progress never extends the 750 ms cap");
        }

        byte[] small=new byte[2*CHUNK+21];
        for (boolean relay : new boolean[]{false,true}) {
            VideoReorder q=new VideoReorder(this,relay);
            q.reset(2);
            q.receive(read(part(2,1,IDR,0,small)),0);
            q.receive(read(part(2,1,IDR,1,small)),100);
            check(q.wantsKey(140)!=relay,"only TL4 suppresses an early repeat IDR request");
            q.receive(read(part(2,1,IDR|PARITY,0,small)),200);
            if (relay) {
                expect("F2/1K");
                check(q.recovered==1 && Arrays.equals(frame,small),"late parity completes the relay IDR");
            } else check(q.lost==1 && q.needKey && events.isEmpty(),"ordinary paths keep the 160 ms limit");
        }

        boolean[] fast={true};
        VideoReorder dynamic=new VideoReorder(this,true,()->fast[0]);
        dynamic.reset(2);
        dynamic.receive(read(part(2,1,IDR,0,small)),0);
        check(dynamic.wantsKey(40),"UDP does not wait for an ordered tail");
        fast[0]=false;
        dynamic.expire(160);
        check(!dynamic.wantsKey(160) && dynamic.lost==0,"fallback applies without restarting");
        fast[0]=true;
        dynamic.expire(161);
        check(dynamic.wantsKey(161) && dynamic.lost==1,"return to UDP clears stale tails");

        VideoReorder q=new VideoReorder(this,true);
        q.reset(2);
        q.receive(read(part(2,1,IDR,0,small)),0);
        q.receive(read(part(2,1,IDR,1,small)),100);
        q.receive(read(part(2,1,IDR,1,small)),210); // Duplicate.
        q.receive(timed(2,1,IDR,2,small,9002),220); // Wrong stamp.
        q.receive(read(status(2,0,2,1)),230);
        q.expire(419);
        check(q.lost==0 && !q.wantsKey(419),"319 ms of silence is still within the relay budget");
        q.receive(read(part(2,1,IDR,2,small)),420);
        check(q.lost==1 && q.lastCompleted==0 && q.wantsKey(420) && events.isEmpty(),
                "duplicates, status and wrong stamp cannot extend 320 ms of inactivity");
        q.receive(read(part(2,2,IDR,0,small)),430);
        q.receive(read(part(2,2,IDR,1,small)),530);
        q.receive(read(part(2,3,0,0,SMALL)),630);
        check(q.lost==3 && q.needKey && events.isEmpty(),"a later picture ends the relay grace period");
        q.receive(read(part(2,4,IDR,0,small)),640);
        q.receive(read(part(2,4,IDR,1,small)),860);
        q.receive(read(part(2,4,IDR|PARITY,0,small)),1179);
        expect("F2/4K");
        check(q.relaySavedIdr==1 && q.lastKeyFrame==4 && q.recovered==1 && !q.wantsKey(1179),
                "recovery IDR survives two ordered relay pauses");
        q.receive(read(part(2,5,0,0,small)),1200);
        q.receive(read(part(2,5,0,1,small)),1300);
        q.receive(read(part(2,5,0,2,small)),1320);
        expect("F2/5P");
        check(q.lastCompleted==5 && q.lost==3 && q.relaySavedP==1 && !q.needKey,
                "a solitary P can complete at the old 120 ms deadline");
        q.receive(read(part(2,6,IDR,0,small)),1330);
        q.receive(read(part(2,6,IDR,1,small)),1550);
        q.reset(3);
        q.receive(read(part(2,6,IDR,2,small)),1560);
        check(q.lastCompleted==0 && q.lastKeyFrame==0 && q.needKey && events.isEmpty(),
                "epoch reset retires even a progressing TL4 IDR");
    }

    private void relayPredictions() throws Exception {
        byte[] data = new byte[2*CHUNK+7];
        new Random(71).nextBytes(data);
        VideoReorder q = new VideoReorder(this,true);
        q.reset(2);
        q.receive(read(part(2,1,IDR,0,SMALL)),0);
        expect("F2/1K");
        q.receive(read(part(2,2,0,0,data)),10);
        q.expire(229);
        check(q.lastCompleted==1 && !q.wantsKey(229),"no speculative IDR in an ordered relay pause");
        q.receive(read(part(2,2,0,1,data)),229);
        q.receive(read(part(2,2,PARITY,0,data)),329);
        expect("F2/2P");
        check(Arrays.equals(frame,data) && q.relaySavedP==1 && q.recovered==1,"late parity restores a P");
        q.receive(read(part(2,3,0,0,data)),330);
        q.receive(read(part(2,3,0,1,data)),530);
        q.receive(read(part(2,3,0,2,data)),650);
        check(q.lastCompleted==2 && q.lost==1 && q.wantsKey(650) && events.isEmpty(),
                "a progressing P expires at 320 ms");
        q.receive(read(part(2,4,IDR,0,SMALL)),660);
        expect("F2/4K");
        q.receive(read(part(2,5,0,0,data)),670);
        q.receive(read(part(2,5,0,0,data)),860);
        q.receive(read(part(2,5,0,1,data)),890);
        check(q.lastCompleted==4 && q.lost==2 && q.wantsKey(890) && events.isEmpty(),
                "duplicate P fragment cannot extend 220 ms inactivity");
        q.receive(read(part(2,6,IDR,0,SMALL)),900);
        expect("F2/6K");
        q.receive(read(part(2,7,0,0,data)),910);
        q.receive(read(part(2,8,0,0,SMALL)),990);
        check(q.lost==4 && q.wantsKey(990) && q.needKey && events.isEmpty(),
                "next picture restores the normal deadline and retires dependent P");
        q.receive(read(part(2,9,IDR,0,SMALL)),1000);
        expect("F2/9K");
        q.receive(read(part(2,11,0,0,SMALL)),1010);
        check(!q.wantsKey(1030),"a short missing predecessor can still arrive");
        q.expire(1050);
        check(q.lost==6 && q.wantsKey(1050),"a true gap still triggers recovery at 40 ms");
    }

    private static void relayRequests() {
        VideoClient.KeyRequests keys = new VideoClient.KeyRequests();
        keys.reset(0);
        check(keys.due(true,0,0) && !keys.sent(true,0,0,false),"first IDR is requested immediately");
        check(!keys.due(true,119,0) && keys.due(true,120,0),"one prompt retry after a lost request");
        check(keys.sent(true,120,0,false) && !keys.due(true,439,0) && keys.due(true,440,0),
                "subsequent requests wait for a relay round trip");
        check(keys.sent(true,440,0,false) && keys.due(true,445,3) && !keys.sent(true,445,3,false),
                "fresh loss after progress does not inherit the old cooldown");
        check(!keys.due(true,564,3) && keys.due(true,565,3),"a new gap gets a rapid retry");
        keys.reset(565);
        check(keys.due(true,565,0) && !keys.sent(true,565,0,false),"no cooldown across epochs");
        check(!keys.sent(true,700,4,true) && keys.due(true,701,4),"still request cannot delay real loss");
        keys.reset(800);
        check(!keys.sent(false,800,0,false) && !keys.due(false,909,1) && keys.due(false,910,1),
                "ordinary paths retain fixed cooldown across progress");
    }

    private void reorderedUdpTail() throws Exception {
        byte[] data = new byte[CHUNK+13];
        for (int tail : new int[]{87,88,120}) {
            VideoReorder q = new VideoReorder(this,true,()->true);
            q.reset(2);
            q.receive(read(part(2,1,IDR,0,SMALL)),0);
            expect("F2/1K");
            q.receive(read(part(2,2,0,0,data)),10);
            check(!q.wantsKey(50) && !q.wantsKey(81) && q.wantsKey(82),"fast solitary P soft threshold");
            int next=tail==120 ? 126 : 90;
            q.receive(read(part(2,3,0,0,SMALL)),next);
            q.receive(read(part(2,3,0,0,SMALL)),next+2);
            q.expire(next+3);
            check(q.lost==0 && !q.wantsKey(next+3) && events.isEmpty(),"one successor can precede a tail");
            q.receive(read(part(2,2,PARITY,0,data)),10+tail);
            if (tail==87) {
                expect("F2/2P"); expect("F2/3P");
                check(q.recovered==1 && !q.needKey && q.lost==0,"delayed parity drains both pictures");
            } else check(q.needKey && q.lost==2 && events.isEmpty(),"duplicate cannot move either deadline");
        }
        VideoReorder q = new VideoReorder(this,true,()->true);
        q.reset(2);
        q.receive(read(part(2,1,IDR,0,SMALL)),0);
        expect("F2/1K");
        q.receive(read(part(2,2,0,0,data)),10);
        q.receive(read(part(2,3,0,0,SMALL)),90);
        q.receive(read(part(2,4,0,0,SMALL)),91);
        check(q.needKey && q.lost==3 && events.isEmpty(),"a second successor ends solitary grace");
        q.receive(read(part(2,5,IDR,0,SMALL)),92);
        expect("F2/5K");
    }

    private void stalledRadio() throws Exception {
        VideoReorder q = new VideoReorder(this);
        q.reset(2);
        q.receive(read(part(2,1,IDR,0,SMALL)),0);
        expect("F2/1K");
        byte[] source = new byte[2*CHUNK+19];
        new Random(44).nextBytes(source);
        q.receive(read(part(2,2,0,0,source)),10);
        q.expire(50);
        check(q.wantsKey(50) && !q.needKey,"request repair without discarding the only P");
        q.expire(100);
        q.receive(read(part(2,2,0,1,source)),110);
        q.receive(read(part(2,2,PARITY,0,source)),129);
        expect("F2/2P");
        check(Arrays.equals(frame,source) && !q.needKey && q.recovered==1 && q.lost==0
                && q.reorderReport().contains("单帧延长补齐 1 帧"),"a delayed train recovers its reference");

        q.receive(read(part(2,3,0,0,source)),130);
        q.receive(read(part(2,3,0,1,source)),197);
        q.receive(read(part(2,4,0,0,SMALL)),201);
        q.receive(read(part(2,3,0,2,source)),202);
        check(q.needKey && q.lost==2 && events.isEmpty(),"queued successor retains 72 ms hard deadline");

        q.receive(read(part(2,5,IDR,0,SMALL)),210);
        expect("F2/5K");
        q.receive(read(part(2,6,0,0,source)),220);
        q.receive(read(part(2,7,0,0,SMALL)),300);
        check(q.needKey && q.lost==4 && events.isEmpty(),"first newer packet ends solitary grace");
        q.receive(read(part(2,8,IDR,0,SMALL)),310);
        expect("F2/8K");
        q.receive(read(part(2,9,0,0,source)),320);
        q.expire(400);
        q.receive(read(part(2,10,IDR,0,SMALL)),401);
        expect("F2/10K");
        check(!q.needKey && q.lost==5 && events.isEmpty(),"fresh key bypasses an overdue tail");
    }

    private void burstRepair() throws Exception {
        VideoReorder q = new VideoReorder(this);
        q.reset(2);
        q.receive(read(part(2,1,IDR,0,SMALL)),0);
        expect("F2/1K");

        // A resumed socket read can itself be the first progress after a gap.
        byte[] shortFrame = new byte[2*CHUNK+19];
        new Random(45).nextBytes(shortFrame);
        q.receive(read(part(2,2,0,0,shortFrame)),10);
        q.receive(read(part(2,3,0,0,SMALL)),26);
        q.receive(read(part(2,2,0,1,shortFrame)),51);
        q.receive(read(part(2,2,PARITY,0,shortFrame)),51);
        check(q.recovered==1 && !q.wantsKey(52) && q.lost==0,"resumed burst saves its reference");
        expect("F2/2P");
        expect("F2/3P");

        // Three consecutive losses on the wire, one per interleaved group.
        byte[] source = new byte[3*GROUP*CHUNK];
        new Random(46).nextBytes(source);
        for (int i=0;i<GROUP;i++) {
            if (i==3) continue;
            for (int g=0;g<3;g++) q.receive(read(part(2,4,0,g*GROUP+i,source)),100+i);
        }
        q.receive(read(part(2,5,0,0,shortFrame)),116);
        q.expire(141);
        check(!q.needKey && q.lost==0,"independent repairable holes retain their reference");
        for (int g=2;g>=0;g--) q.receive(read(part(2,4,PARITY,g*GROUP,source)),150-g);
        expect("F2/4P");
        check(Arrays.equals(frame,source),"all three interleaved groups restored byte for byte");
        q.receive(read(part(2,5,0,1,shortFrame)),151);
        q.receive(read(part(2,5,0,2,shortFrame)),151);
        expect("F2/5P");
        check(q.recovered==4 && !q.wantsKey(151),"late parity drains the whole chain");

        // Two missing in the same group cannot be reconstructed. Late parity
        // for a complete group cannot hide the gap or extend the reference.
        for (int i=2;i<3*GROUP;i++) q.receive(read(part(2,6,0,i,source)),160);
        q.receive(read(part(2,6,PARITY,0,source)),161);
        q.receive(read(part(2,7,0,0,SMALL)),176);
        q.receive(timed(2,6,0,0,source,9002),197);
        q.receive(read(part(2,6,PARITY,GROUP,source)),198);
        check(q.wantsKey(198),"inconsistent stamp and irrelevant parity are not progress");
        q.receive(read(part(2,6,0,2,source)),200);
        check(q.needKey && q.lost==2 && events.isEmpty(),"no false repair or dependent delivery");
        q.receive(read(part(2,8,IDR,0,shortFrame)),210);
        q.receive(read(part(2,8,IDR,1,shortFrame)),351);
        q.receive(read(part(2,8,IDR|PARITY,0,shortFrame)),352);
        expect("F2/8K");
        check(Arrays.equals(frame,shortFrame) && !q.wantsKey(353),"resumed IDR within hard cap");
    }

    private Packet timed(int epoch, int number, int flags, int index, byte[] data, int stamp) throws Exception {
        byte[] clear = part(epoch,number,flags,index,data);
        ByteBuffer.wrap(clear).putInt(HEADER-4,stamp);
        return read(clear);
    }

    private void timing() throws Exception {
        VideoReorder q = new VideoReorder(this);
        q.reset(2);
        q.receive(timed(2,1,IDR,0,SMALL,-25),0);
        check(lastStamp==-25,"preserve unsigned sender stamp bits on delivery");
        q.receive(timed(2,2,0,0,SMALL,25),50); // UInt32 millisecond wrap on the Mac.
        q.receive(timed(2,3,0,0,SMALL,41),120);
        byte[] key = new byte[CHUNK+1];
        q.receive(timed(2,4,IDR,0,key,58),134);
        q.receive(timed(2,4,IDR,1,key,58),174);
        check(lastStamp==58,"last fragment must keep the original sender stamp");
        q.receive(timed(2,5,0,0,SMALL,74),181);
        q.receive(timed(2,6,0,0,SMALL,324),443);
        q.receive(timed(2,8,IDR,0,SMALL,360),525);
        q.reset(3);
        q.receive(timed(3,1,IDR,0,SMALL,420),585);
        q.reset(3);
        q.receive(timed(3,2,IDR,0,SMALL,480),645);
        String report = q.reorderReport();
        check(report.contains("关键帧 5 帧，首片到补齐至少 33 ms 共 1 帧，后续起发间隔至少 33 ms 共 1 次")
                && report.contains("连续帧 4 对，起发间隔合计 99 ms，另有起发相隔至少 250 ms 共 1 对")
                && report.contains("50 ms 共 3 次，起发已达 1 次，首片才达 1 次，组帧交付才达 1 次，最长 70 ms")
                && report.contains("跳号长间隔 1 次"),"stamp wrap, interval stages, idle, missing frames and resets");
        check(events.size()==9,"timing must not change delivery");
        check(!report.contains("443 组帧"),"no 443 metrics on the local path");
        events.clear();
    }

    private void timedPicture(VideoReorder q,int n,byte[] bytes,int start,int end) throws Exception {
        int last = (bytes.length-1)/CHUNK;
        for (int i=0;i<=last;i++)
            q.receive(timed(2,n,n==1 ? IDR : 0,i,bytes,n*16),i==last ? end : start);
    }

    private void largePredictionTiming() throws Exception {
        boolean[] fast = {true};
        VideoReorder q = new VideoReorder(this,true,()->fast[0]);
        q.reset(2);
        byte[] large = new byte[24*CHUNK+1];
        timedPicture(q,1,large,0,0);       // IDR
        timedPicture(q,2,large,10,58);     // assembly gap
        timedPicture(q,3,large,115,148);   // first packet already late
        timedPicture(q,4,large,159,170);
        timedPicture(q,5,new byte[24*CHUNK],181,229);  // exactly at size threshold
        fast[0] = false;
        timedPicture(q,6,large,230,288);   // ordered fallback
        fast[0] = true;
        byte[] small = new byte[CHUNK+1];
        q.receive(timed(2,7,0,0,small,112),300);
        timedPicture(q,8,large,304,304);   // complete but waiting for its predecessor
        q.receive(timed(2,7,0,1,small,112),339);
        String report = q.reorderReport();
        check(report.contains("组帧交付才达 3 次") && report.contains(
                "443 组帧 · 大预测帧 4 帧，交付才达 50 ms 共 1 次，首片至交付至少 33 ms 共 3 次，最长 48 ms。"),report);
        check(events.size()==8,"timing classification must not alter delivery");
    }

    private SocketAddress target;
    private int seq, flags, generation;
    private byte[] previousNonce;

    private ByteBuffer queuePayload(ByteBuffer packet, long number, int epoch, int image) throws Exception {
        check(packet != null && packet.remaining()==MIN_PACKET,"sealed queue report");
        Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
        c.init(Cipher.DECRYPT_MODE,invite.key,new GCMParameterSpec(128,packet.array(),0,12));
        ByteBuffer b = ByteBuffer.wrap(c.doFinal(packet.array(),12,56));
        check(b.getInt()==0x544c5131 && b.getLong()==CLIENT && b.getLong()==number &&
                b.getInt()==epoch && b.getInt()==image,"TLQ1 header");
        return b;
    }

    private void queueSamples() throws Exception {
        VideoClient.QueueSamples q = new VideoClient.QueueSamples();
        q.reset(2);
        int bytes = MIN_PACKET+SMALL.length;
        long start = Integer.MAX_VALUE-50L;
        q.receive(timed(2,1,IDR,0,SMALL,-25),bytes,start);
        q.receive(read(status(2,0,2,1)),MIN_PACKET,start+1);
        q.receive(timed(1,100,IDR,0,SMALL,1),bytes,start+2);
        q.receive(timed(2,3,0,0,SMALL,35),bytes,start+100);
        q.receive(timed(2,2,0,0,SMALL,25),bytes,start+103);
        q.receive(timed(2,3,0,0,SMALL,35),bytes,start+109);
        check(q.report(wire,2,1,start+109)==null,"old epoch cannot consume the sample");
        ByteBuffer b=queuePayload(q.report(wire,3,2,start+110),3,2,3);
        check(b.getInt()==40 && b.getInt()==4*bytes && b.getInt()==110 && !b.hasRemaining(),
                "wrapped transit, first arrival only, count every valid datagram including duplicates");
        q.receive(timed(2,3,0,0,SMALL,35),bytes,start+180);
        check(q.report(wire,4,2,start+210)==null,"duplicates cannot generate a new report");
        q.receive(timed(2,4,0,0,SMALL,150),bytes,start+211);
        check(q.report(wire,5,2,start+309)==null,"rate limit");
        b=queuePayload(q.report(wire,6,2,start+310),6,2,4);
        check(b.getInt()==36 && b.getInt()==bytes && b.getInt()==100,"consecutive interval");
        q.receive(timed(2,5,0,0,SMALL,280),bytes,start+325);
        check(q.report(wire,7,2,start+500)==null,"do not send stale samples");
        q.receive(timed(2,6,0,0,SMALL,295),bytes,start+1050);
        b=queuePayload(q.report(wire,8,2,start+1150),8,2,6);
        check(b.getInt()==0 && b.getInt()==bytes,"new baseline after interruption");
        q.reset(2);
        q.receive(timed(2,6,0,0,SMALL,295),bytes,start+1160);
        check(q.report(wire,9,2,start+1260)==null,"same-epoch resync cannot sample old frame");
        q.reset(3);
        for (int i=0;i<=101;i++) {
            int t=i*100;
            q.receive(timed(3,i+1,i==0 ? IDR : 0,0,SMALL,i==0 ? 0 : t-30),bytes,t);
            if (i==0) continue;
            b=queuePayload(q.report(wire,i,3,t),i,3,i+1);
            check(b.getInt()==(i<=100 ? 30 : 0),"expire the 10s minimum");
        }
        Packet packet=timed(3,103,IDR,0,new byte[CHUNK],10100);
        for(int i=0;i<14_000;i++) q.receive(packet,MAX_PACKET,10110);
        check(q.report(wire,104,3,10200)==null,"discard implausible byte totals");
    }

    private void queueLoopback() throws Exception {
        try (DatagramSocket socket = new DatagramSocket(new InetSocketAddress(invite.peer.getAddress(),0))) {
            socket.setSoTimeout(1500);
            VideoClient video = new VideoClient(invite,socket.getLocalPort(),CLIENT,this,true,true,()->true);
            video.start();
            try {
                feedback(socket);
                send(socket,status(2,0,2,seq));
                expect("S2/1/0/2");
                feedback(socket);
                check(flags==REQUEST_IDR,"IDR request precedes measurements");
                int frame=0;
                for (int i=0;i<24;i++) {
                    send(socket,status(2,0,2,seq));
                    frame++;
                    send(socket,part(2,frame,frame==1 ? IDR : 0,0,SMALL));
                    expect("F2/"+frame+(frame==1 ? "K" : "P"));
                    ByteBuffer b=readFeedback(socket);
                    int magic=b.getInt();
                    check(b.getLong()==CLIENT,"feedback client");
                    if (magic==0x544c5131) {
                        check(b.getLong()==seq && b.getInt()==2,"sample reuses successful TLC1 sequence");
                        int image=b.getInt(), delay=b.getInt(), bytes=b.getInt(), interval=b.getInt();
                        check(image>0 && image<=frame && delay>=0 && delay<=5000 &&
                                bytes==image*(MIN_PACKET+SMALL.length) && interval>=100 && interval<=250,
                                "real TLQ1 ranges and received bytes");
                        feedback(socket); // Next ordinary sequence was not consumed by the sample.
                        return;
                    }
                    check(magic==0x544c4331 && b.getLong()==++seq && b.getInt()==2,"ordinary ACK first");
                    Thread.sleep(15);
                }
                throw new AssertionError("no queue feedback");
            } finally {
                video.close();
            }
        }
    }

    private ByteBuffer readFeedback(DatagramSocket socket) throws Exception {
        DatagramPacket p = new DatagramPacket(new byte[69],69);
        socket.receive(p);
        check(p.getLength()==68 && (target==null || target.equals(p.getSocketAddress())),"feedback peer");
        target = p.getSocketAddress();
        byte[] nonce = Arrays.copyOf(p.getData(),12);
        check(!Arrays.equals(nonce,previousNonce),"feedback and viewport must use independent nonces");
        previousNonce = nonce;
        Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
        c.init(Cipher.DECRYPT_MODE,invite.key,new GCMParameterSpec(128,p.getData(),0,12));
        return ByteBuffer.wrap(c.doFinal(p.getData(),12,56));
    }

    private void feedback(DatagramSocket socket) throws Exception {
        ByteBuffer b = readFeedback(socket);
        check(b.getInt()==0x544c4331 && b.getLong()==CLIENT && b.getLong()==++seq,"feedback header");
        generation = b.getInt();
        check(b.getInt()>=0,"nonnegative last frame");
        flags = b.getInt();
        check(flags>=0 && flags<=3 && b.getInt()>=0 && b.getInt()>=0,"feedback bounds");
    }

    private void viewport(DatagramSocket socket, int epoch, int width, int height, int hz) throws Exception {
        ByteBuffer b = readFeedback(socket);
        check(b.getInt()==0x544c5231 && b.getLong()==CLIENT && b.getLong()==seq && b.getInt()==epoch
                && generation==epoch,"TLR1 must follow an ordinary feedback sequence in the same epoch");
        check(b.getInt()==width && b.getInt()==height && b.getInt()==hz && b.getInt()==0 && !b.hasRemaining(),
                "TLR1 visible pixels, rounded display rate and reserved word");
    }

    private void viewportLoopback() throws Exception {
        try (DatagramSocket socket = new DatagramSocket(new InetSocketAddress(invite.peer.getAddress(),0))) {
            socket.setSoTimeout(1500);
            VideoClient video = new VideoClient(invite,socket.getLocalPort(),CLIENT,this,true,true,()->true);
            video.viewport(2880,1800,143.93f);
            video.start();
            try {
                feedback(socket);
                viewport(socket,0,2880,1800,144);
                send(socket,status(1,0,0,seq));
                expect("S1/0/0/0");
                feedback(socket);
                viewport(socket,1,2880,1800,144);
                video.viewport(1800,2880,119.99f);
                feedback(socket);
                viewport(socket,1,1800,2880,120);
                video.viewport(1350,1800,120);
                feedback(socket);
                viewport(socket,1,1350,1800,120);
                video.viewport(0,1800,120);
                video.viewport(1350,1800,Float.NaN);
                video.viewport(1350,1800,120.1f);
                // The paused client has 200 ms heartbeat packets. Repeated
                // measurements must not append a hint to every one of them.
                feedback(socket);
                feedback(socket);
                feedback(socket);
                viewport(socket,1,1350,1800,120);
                send(socket,status(2,0,2,seq));
                expect("S2/1/0/2");
                feedback(socket);
                check(flags==REQUEST_IDR,"viewport report must not suppress the keyframe request");
                viewport(socket,2,1350,1800,120);
            } finally {
                video.close();
            }
        }
    }

    private void repairLoopback(boolean prediction) throws Exception {
        try (DatagramSocket socket = new DatagramSocket(new InetSocketAddress(invite.peer.getAddress(),0))) {
            socket.setSoTimeout(1500);
            VideoClient video = new VideoClient(invite,socket.getLocalPort(),CLIENT,this,true,true,()->true);
            video.start();
            try {
                feedback(socket);
                send(socket,status(2,0,2,seq));
                expect("S2/1/0/2");
                feedback(socket);
                check(flags==REQUEST_IDR,"initial IDR request");
                if (prediction) {
                    send(socket,part(2,1,IDR,0,SMALL));
                    expect("F2/1K");
                    feedback(socket);
                    send(socket,part(2,3,0,0,SMALL));
                } else {
                    // Only the short tail is needed to prove loss of earlier blocks.
                    send(socket,part(2,1,IDR,95,new byte[95*CHUNK+12]));
                }
                feedback(socket);
                check(flags==0 && generation==2,"selective repair does not request a new IDR");
                ByteBuffer b = readFeedback(socket);
                check(b.getInt()==0x544c4e31 && b.getLong()==CLIENT && b.getLong()==seq && b.getInt()==2
                        && b.getInt()==(prediction ? 2 : 1) && b.getInt()==0
                        && b.getLong()==(prediction ? 0xffL : 0xffffL) && !b.hasRemaining(),
                        "TLN1 after successful ordinary feedback, same sequence and peer");
                if (prediction) {
                    send(socket,part(2,2,0,0,SMALL));
                    expect("F2/2P");
                    expect("F2/3P");
                }
            } finally {
                video.close();
            }
        }
    }

    private void send(DatagramSocket socket, byte[] clear) throws Exception {
        byte[] box = seal(clear);
        socket.send(new DatagramPacket(box,box.length,target));
    }

    private void stillRefresh(VideoClient video, DatagramSocket socket) throws Exception {
        // Simulate a held decoder output followed by motion before the
        // requested IDR arrives. A soft request must preserve the reference.
        video.requestStill(2,1);
        for (int i=0;i<3;i++) {
            feedback(socket);
            send(socket,status(2,0,2,seq));
            if (flags==REQUEST_IDR) break;
        }
        check(flags==REQUEST_IDR && generation==2,"still refresh sent");
        send(socket,part(2,2,0,0,SMALL));
        expect("F2/2P");
        video.requestStill(2,1); // Delayed decoder callback for a superseded frame.
        for (int i=0;i<3;i++) {
            feedback(socket);
            check(flags==0,"motion cancels pending still retries and old callbacks");
            send(socket,status(2,0,2,seq));
        }
        video.requestStill(2,2);
        int asks = 0;
        for (int i=0;i<9;i++) {
            feedback(socket);
            if (flags==REQUEST_IDR) asks++;
            send(socket,status(2,0,2,seq));
        }
        check(asks==2 && video.report().contains("静止补帧实际发送 3 次"),
                "missing still refresh gets at most one retry");
        send(socket,part(2,3,0,0,SMALL));
        expect("F2/3P");
        // Real loss still has to stop dependent frames and request a key.
        video.requestKeyframe();
        feedback(socket);
        check(flags==REQUEST_IDR,"forced resync");
        send(socket,status(2,0,2,seq));
        send(socket,part(2,4,0,0,SMALL));
        send(socket,part(2,5,IDR,0,SMALL));
        expect("F2/5K");
    }

    private void meshStatus() throws Exception {
        try (DatagramSocket socket = new DatagramSocket(new InetSocketAddress(invite.peer.getAddress(),0))) {
            socket.setSoTimeout(1500);
            VideoClient video = new VideoClient(invite,socket.getLocalPort(),CLIENT,this,true);
            video.start();
            try {
                feedback(socket);
                Thread.sleep(1200);
                send(socket,status(2,0,2,seq));
                expect("S2/1/0/2");
                do { feedback(socket); } while (generation!=2);
                Thread.sleep(800);
                send(socket,status(2,0,2,seq));
                send(socket,part(2,1,IDR,0,SMALL));
                expect("F2/1K");
                feedback(socket);
                long start=System.nanoTime();
                expect("S2/2/0/2");
                check(System.nanoTime()-start < 1_400_000_000L,"silence still hides the screen within one second");
                send(socket,status(2,0,2,seq));
                send(socket,part(2,2,IDR,0,SMALL));
                check(events.poll(120,TimeUnit.MILLISECONDS)==null,"pre-blackout echo must not resume video");
                // Feed challenges in order until one issued after the outage is acknowledged.
                for (int i=0;i<32 && events.isEmpty();i++) {
                    feedback(socket);
                    send(socket,status(2,0,2,seq));
                    Thread.sleep(3);
                }
                expect("S2/1/0/2");
                check(video.report().contains("超时遮蔽 1 次"),"no false blackout during slow initial subscribe");
            } finally {
                video.close();
            }
        }
    }

    private void loopback(boolean fullSize) throws Exception {
        try (DatagramSocket socket = new DatagramSocket(new InetSocketAddress(invite.peer.getAddress(),0))) {
            socket.setSoTimeout(1500);
            VideoClient video = new VideoClient(invite,socket.getLocalPort(),CLIENT,this);
            video.start();
            try {
                feedback(socket);
                check(generation==0 && flags==0,"initial subscribe");
                send(socket,status(9,0,2,seq+1)); // A future ack must not advance the epoch.
                send(socket,status(1,0,0,seq));
                expect("S1/0/0/0");
                send(socket,status(2,0,2,seq)); // Local start with old echo only hides.
                expect("S1/2/0/0");
                feedback(socket);
                send(socket,status(2,0,2,seq));
                expect("S2/1/0/2");
                feedback(socket);
                check(generation==2 && flags==REQUEST_IDR,"first IDR request");
                send(socket,status(2,0,2,seq));
                // Some test sandboxes cap loopback UDP below one complete fragment.
                // format() and reorder() always exercise the full-size authenticated data.
                byte[] key = fullSize ? new byte[CHUNK+361] : SMALL;
                if (fullSize) new Random(25).nextBytes(key);
                send(socket,part(2,1,IDR,0,key));
                if (fullSize) send(socket,part(2,1,IDR|PARITY,0,key));
                expect("F2/1K");
                check(Arrays.equals(frame,key) && video.recovered()==(fullSize?1:0),"loopback bytes");
                stillRefresh(video,socket);
                video.switchDisplay();
                expect("S2/2/0/2");
                feedback(socket);
                check(flags==SWITCH && generation==2,"switch");
                send(socket,status(2,0,2,seq));
                send(socket,part(2,2,IDR,0,SMALL));
                feedback(socket);
                check(flags==SWITCH && generation==2,"retry switch in old epoch");
                send(socket,status(3,1,2,seq));
                expect("S3/1/1/2");
                feedback(socket);
                check(flags==REQUEST_IDR && generation==3,"no repeated switch");
                send(socket,status(3,1,2,seq));
                send(socket,part(2,3,IDR,0,SMALL));
                send(socket,part(3,1,IDR,0,SMALL));
                expect("F3/1K");
                int old = seq;
                // Keep echoing a stale sequence beyond the 1 s lease,
                // independent of the normal feedback cadence.
                long until = System.nanoTime()+1_050_000_000L;
                while (System.nanoTime()<until) {
                    feedback(socket);
                    send(socket,status(3,1,2,old));
                }
                expect("S3/2/1/2");
                send(socket,part(3,2,IDR,0,SMALL));
                send(socket,status(3,1,2,seq));
                expect("S3/1/1/2");
                send(socket,part(3,3,IDR,0,SMALL));
                expect("F3/3K");
                send(socket,status(4,0,0,seq));
                expect("S3/2/1/2");
                feedback(socket);
                send(socket,status(4,0,0,seq));
                expect("S4/0/0/0");
                check(video.report().contains("超时遮蔽 1 次")
                        && video.statusAge(System.nanoTime()/1000000L) >= 0,
                        "only the lost status lease counts, not switching displays");
            } finally {
                video.close();
            }
        }
    }

    private static void relayFeedback() {
        check(VideoClient.feedbackInterval(true,1,1,0,1)==0,"TL4 acknowledge first completed frame immediately");
        check(VideoClient.feedbackInterval(true,1,5,2,4)==0,"TL4 ACK on recovery even if a P shares the batch");
        check(VideoClient.feedbackInterval(true,1,4,3,1)==25,"TL4 coalesce advancing feedback");
        check(VideoClient.feedbackInterval(true,1,4,4,4)==120,"TL4 idle cadence unchanged");
        check(VideoClient.feedbackInterval(false,1,4,3,4)==120,"local feedback unchanged");
        check(VideoClient.feedbackInterval(true,2,1,0,1)==80 && VideoClient.feedbackInterval(true,0,1,0,1)==200,
                "hidden and unsubscribed cadence unchanged");
        check(VideoClient.feedbackInterval(true,1,4,3,4,true)==0,"UDP IDR immediate");
        check(VideoClient.feedbackInterval(true,1,4,4,4,true)==120,"UDP idle unchanged");
        check(VideoClient.feedbackInterval(true,1,4,3,1,true)==6,"UDP coalesces a short burst");
        for (int hz:new int[]{60,90,120}) for (int n=2;n<=hz+1;n++) {
            int delta=(n-1)*1000/hz-(n-2)*1000/hz;
            check(delta>=VideoClient.feedbackInterval(true,1,n,n-1,1,true),"UDP "+hz+" fps ACK");
        }
        // Feed a full second of evenly spaced frames, then a 12-frame burst.
        // Simulated time avoids depending on the host scheduler for 25 ms bounds.
        int reported=1, last=0;
        for (int n=2;n<=31;n++) {
            int t=(n-1)*1000/30;
            check(t-last>=VideoClient.feedbackInterval(true,1,n,reported,1),
                    "regular 30 fps progress must not wait for a second picture");
            last=t;
            reported=n;
        }
        int count=0;
        for (int t=1001;t<1145;t++) {
            int completed=Math.min(43,31+t-1000);
            if (t-last<VideoClient.feedbackInterval(true,1,completed,reported,1)) continue;
            last=t;
            reported=completed;
            count++;
        }
        check(count==1 && last==1025 && reported==43,
                "one cumulative ACK for a burst, then no early idle ping");
        check(VideoClient.feedbackInterval(true,1,44,43,44)==0,"IDR bypasses burst throttle");
    }

    public static void main(String[] args) throws Exception {
        relayFeedback();
        new VideoClientTest().queueSamples();
        new VideoClientTest().queueLoopback();
        System.out.println("PASS   TLQ1 首片排队与吞吐、时钟回绕、10 秒基线、切屏与超时重置、普通回执优先");
        System.out.println("PASS   TL4 UDP 每秒 60/90/120 帧和 TCP 每秒 30 帧逐帧确认，12 帧突发累计确认一次，关键帧立即确认，静止保活不变");
        new VideoClientTest().viewportLoopback();
        new VideoClientTest().repairLoopback(false);
        new VideoClientTest().repairLoopback(true);
        new VideoClientTest().largeKeyframes();
        new VideoClientTest().pacedKeyframes();
        new VideoClientTest().predictionRepairs();
        new VideoClientTest().reorderedUdpTail();
        new VideoClientTest().swipeRecovery();
        new VideoClientTest().missingKeyRecovery();
        System.out.println("PASS   TLN1 700 ms 交错首发、仅延迟与连续丢片、补片预算和预测帧单次修复");
        System.out.println("PASS   TLN1 大关键帧选择性补片、纠错优先、轮转与限速、尾片、切屏与硬时限");
        System.out.println("PASS   TLR1 首次、旋转、分屏、刷新率、定期与共享代际变更上报，反馈序号和随机数独立校验");
        VideoClientTest test = new VideoClientTest();
        test.format();
        test.reorder();
        test.delayedFragments();
        test.relayKeyframes();
        test.relayPredictions();
        relayRequests();
        System.out.println("PASS   TL4 单帧等待与重复片时限、恢复关键帧立即确认、真实断链快速重试及持续无进展退避");
        test.stalledRadio();
        test.burstRepair();
        test.timing();
        new VideoClientTest().largePredictionTiming();
        test.loopback(args.length==1 && "--full-size".equals(args[0]));
        new VideoClientTest().meshStatus();
        System.out.println("PASS   私网延迟 1200 ms 首次订阅与 800 ms 画面状态，失联一秒遮蔽且旧回执不能恢复");
        System.out.println("PASS   视频认证、分片边界、乱序、异或恢复、单帧延长与积压硬时限、分段间隔与时间戳回绕、静止补帧保留后续运动、缺帧重同步、切屏、重放与超时遮黑");
    }
}
