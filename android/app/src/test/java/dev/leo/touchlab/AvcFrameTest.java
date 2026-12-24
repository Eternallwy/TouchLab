package dev.leo.touchlab;

import java.util.Arrays;

public final class AvcFrameTest {
    private static AvcFrame.Config parse(int... bytes) {
        byte[] data = new byte[bytes.length];
        for (int i=0;i<bytes.length;i++) data[i]=(byte)bytes[i];
        return new AvcFrame(data,true,1920,1080).config();
    }

    private static void decoderProgress() {
        AvcFrame.DecodeWindow w = new AvcFrame.DecodeWindow();
        // Some decoders withhold one or two outputs on an unchanged desktop.
        w.queued(10,0,true);
        assert !w.requestRefresh(199_999);
        assert w.requestRefresh(200_000);
        assert w.optionalRefresh(true) && !w.optionalRefresh(false);
        w.queued(20,210_000,true);
        assert !w.optionalRefresh(true);
        assert !w.requestRefresh(900_000) && !w.requestRefresh(6_000_000);
        assert w.pending() && w.idleWaitMs(6_000_000)>0;
        assert !w.inputBlocked(6_000_000) : "idle time must not count as blocked input";
        assert w.completed(10)==0 && w.pending();
        assert w.completed(20)==0 && !w.pending();
        assert !w.requestRefresh(7_000_000);

        // Pending tail after motion may ask once for a refresh. An output newer
        // than a dropped input retires both, even several seconds later.
        w.queued(30,8_000_000,false);
        assert w.requestRefresh(8_210_000);
        w.queued(40,8_250_000,true);
        assert !w.requestRefresh(9_000_000);
        assert w.completed(40)==1 && !w.pending();

        for (int i=0;i<4;i++) w.queued(50+i,10_000_000+i,false);
        assert w.full() && !w.requestRefresh(15_000_000);
        assert !w.inputBlocked(15_000_000);
        assert !w.inputBlocked(15_499_999);
        assert w.inputBlocked(15_500_000);
        w.reset();
        assert !w.pending() && !w.requestRefresh(20_000_000);
        assert !w.inputBlocked(20_000_000);
        w.queued(1,20_010_000,true);
        assert !w.inputBlocked(20_800_000) : "new input clears previous blockage";
        assert w.completed(1)==0 && !w.pending();
        assert !w.inputBlocked(21_500_000) : "output progress clears previous blockage";
    }

    private static void renderClock() {
        AvcFrame.RenderClock clock = new AvcFrame.RenderClock();
        long step = AvcFrame.RenderClock.TICK_US;
        long start = 2_000_000;
        assert clock.targetUs(start,start-12_000,0)==start;
        for (int i=1;i<=600;i++) {
            long now = start+step*i-(i%3)*4_000;
            assert clock.targetUs(now,now-10_000,0)==start+step*i;
        }
        long resume = start + step*700;
        assert clock.targetUs(resume,resume-11_000,0)==resume;
        assert clock.targetUs(resume+100,resume,0)==resume+step;
        long t = resume+200;
        long late = clock.targetUs(t,t-41_000,2);
        assert late>=resume+step && late<=t+step;
        clock.reset();
        assert clock.targetUs(t,t,0)==t;
        assert clock.targetUs(t+500,t-34_000,0)==t+500;
        assert clock.targetUs(t+1_000,t,2)==t+1_000;
        long last = t+1_000;
        for (long now=t+1_000;now<t+500_000;now+=200) {
            long target = clock.targetUs(now,now-12_000,0);
            assert target>=last && target>=now && target-now<=step;
            last=target;
        }
    }

    private static void refreshAlignment() {
        AvcFrame.RenderClock clock = new AvcFrame.RenderClock();
        int grid = AvcFrame.RenderClock.periodUs(119.99f);
        assert grid==8333 && AvcFrame.RenderClock.periodUs(59.94f)==16667;
        assert AvcFrame.RenderClock.periodUs(90)==11111 && AvcFrame.RenderClock.periodUs(Float.NaN)==0;
        long start = 6_000_000, step = AvcFrame.RenderClock.TICK_US;
        long last = 0;
        for (int i=0;i<600;i++) {
            long arrival = start+i*step+(i%4-2)*2_000;
            long now = arrival+12_000+(i%3)*1_000;
            long pulse = start+((now-start)/grid)*grid;
            long due = clock.targetUs(now,arrival,0,pulse,grid);
            assert due>=now && due-now<=26_000;
            if (i==0) assert due==now && !clock.aligned;
            else if (i==1) assert (due-start)%grid==0 && clock.aligned;
            else assert due-last==step && clock.aligned : "a burst must not shift the schedule";
            last=due;
        }
        long t = last+2_000_000;
        assert clock.targetUs(t,t-12_000,0,t-10_000,grid)==t && !clock.aligned;
        assert clock.targetUs(t+step,t+step-12_000,2,t,grid)==t+step && !clock.aligned;
        assert clock.targetUs(t+4*step,t+step+100,0,t,grid)==t+4*step && !clock.aligned;
        clock.reset();
        AvcFrame.RenderClock standard = new AvcFrame.RenderClock();
        for (long now=t;now<t+800_000;now+=9000) {
            assert clock.targetUs(now,now-8000,0,now-600_000,grid)==standard.targetUs(now,now-8000,0);
            assert !clock.aligned;
        }
        // Toggle, resize and stale tick fallbacks must never regress the Surface clock.
        last=0;
        for (long i=1;i<=4000;i++) {
            long now=t+1_000_000+i*4100;
            long due=clock.targetUs(now,now-10_000,i%9==0?2:0,i%11==0?0:now-6000,i%17==0?16667:grid);
            assert due>=last && due>=now && due-now<=26_000;
            last=due;
        }
        clock.reset();
        assert clock.targetUs(t,t-9000,0,t-5000,grid)==t;
    }

    private static AvcFrame sample(int n, long arrivedUs, int sentMs) {
        return new AvcFrame(new byte[]{1},n==1,1920,1246,n,arrivedUs,sentMs);
    }

    private static void arrivalClock() {
        AvcFrame.ArrivalClock arrival = new AvcFrame.ArrivalClock();
        long t = 80_000_000;
        assert arrival.slot(sample(1,t-33_334,-42))==0;
        assert arrival.slot(sample(2,t-16_667,-25))==0;
        assert arrival.slot(sample(3,t,-9))==0;
        long early = arrival.slot(sample(4,t+11_000,8));
        assert early==t+16_167 : "wrap on the sender clock must not reset playout";
        assert AvcFrame.ArrivalClock.holdUs(t+11_000,early,false,false)==4_000;
        assert AvcFrame.ArrivalClock.holdUs(t+11_000,early,true,false)==0;
        assert AvcFrame.ArrivalClock.holdUs(t+11_000,early,false,true)==0;
        assert AvcFrame.ArrivalClock.holdUs(t+18_000,early,false,false)==0;
        long delayed = arrival.slot(sample(5,t+45_000,25));
        assert delayed==early+17_167 : "a late packet must not shift the clock by its entire delay";
        assert arrival.slot(sample(6,t+46_000,41))>0;
        assert arrival.slot(sample(8,t+56_000,58))==0 : "missing frame";
        assert arrival.slot(sample(9,t+72_000,41))==0 : "reversed sender timestamp";
        assert arrival.slot(sample(10,t+150_000,58))==0 : "radio pause";
        assert arrival.slot(sample(11,t+152_000,160))==0 : "sparse sender";
        for (int hz:new int[]{24,30,40,45,50}) {
            arrival.reset();
            for (int i=1;i<=600;i++)
                assert arrival.slot(sample(i,t+i*1_000_000L/hz,i*1000/hz))==0 : "do not buffer "+hz+" fps";
        }

        AvcFrame.DecodeWindow w = new AvcFrame.DecodeWindow();
        w.queued(100,102,true,0);
        w.queued(110,112,false,109);
        w.queued(120,122,false,121);
        assert w.completed(110)==1 && w.completedSlotUs()==109 : "skipped output lost its successor's slot";
        assert w.completed(119)==0 && w.completedSlotUs()==0 : "rewritten PTS cannot borrow another slot";
        w.reset();
        assert w.completedSlotUs()==0 && !w.pending();
    }

    private static void steadyClock() {
        for (int grid:new int[]{8333,16667}) {
            long base = 6_000_000;
            AvcFrame.RenderClock render = new AvcFrame.RenderClock();
            AvcFrame.ArrivalClock arrival = new AvcFrame.ArrivalClock();
            long last=0, step = grid==8333 ? 2L*grid : grid;
            int regular=0;
            for (int i=0;i<1800;i++) {
                long t=base+i*step;
                long a=t+(i%2==0 ? 2400 : -2400);
                long slot=arrival.slot(sample(i+1,a,(int)(i*step/1000)-199));
                long held=AvcFrame.ArrivalClock.holdUs(a,slot,false,false);
                long now=a+held+14_000;
                long pulse=base+(now-base)/grid*grid;
                long next=render.steadyTargetUs(now,a,slot,0,pulse,grid);
                if (i<3) assert next==now && !render.paced;
                else assert render.paced;
                assert next>=now && next>=last && next-now<=16_667 && next-a<=32_000;
                if (Math.abs(next-last-step)<=200) regular++;
                last=next;
            }
            assert regular>=1750 : "unstable requested cadence "+regular;
            long t=last+200_000;
            assert render.steadyTargetUs(t,t-13_000,0,0,t,grid)==t && !render.paced;
            t+=step;
            assert render.steadyTargetUs(t,t-10_000,t-10_000,2,t,grid)==t && !render.paced;
            t+=step;
            assert render.steadyTargetUs(t,t-33_000,t-30_000,0,t,grid)==t && !render.paced;
            render.changeMode();
            assert render.targetUs(t,t-10_000,0)>=t;
        }
        AvcFrame.RenderClock r=new AvcFrame.RenderClock(), fallback=new AvcFrame.RenderClock();
        long prior=0;
        for (int i=0;i<1000;i++) {
            long t=10_000_000+i*15_200L;
            long due=r.steadyTargetUs(t,t-10_000,t-10_000,0,t-500_001,8333);
            assert due==fallback.targetUs(t,t-10_000,0) && !r.paced;
            prior=due;
        }
        for (int i=0;i<2000;i++) {
            long now=25_210_000+i*5_000L;
            if (i%7==0) r.changeMode();
            long due=i%3==0 ? r.targetUs(now,now-8_000,0) :
                    r.steadyTargetUs(now,now-8_000,now-9_000,i%5,now-2000,i%4==0?16667:8333);
            assert due>=now && due>=prior && due-now<=16_667;
            prior=due;
        }
    }

    private static void relayClock() {
        assert AvcFrame.RenderClock.periodUs(144)==6944;
        assert AvcFrame.RenderClock.relayPeriodUs(143.91f)==6944;
        assert AvcFrame.RenderClock.relayPeriodUs(120)==8333;
        assert AvcFrame.RenderClock.relayPeriodUs(60)==16667;
        assert AvcFrame.RenderClock.relayPeriodUs(Float.NaN)==0;
        AvcFrame.ArrivalClock arrival=new AvcFrame.ArrivalClock();
        AvcFrame.RenderClock clock=new AvcFrame.RenderClock();
        int grid=6944;
        long start=8_000_000;
        assert arrival.relaySlot(sample(1,start,-50))==0;
        assert arrival.relaySlot(sample(2,start+38_000,-17))==0 : "late frame";
        long slot=arrival.relaySlot(sample(3,start+51_000,16));
        assert slot==start+71_000 : "wrap and source interval";
        long now=start+58_000;
        assert clock.relayTargetUs(now,now-7000,slot,true,now,grid)==now && !clock.paced;
        assert clock.relayTargetUs(now,now-7000,slot,false,now-500_001,grid)==now;
        assert clock.relayTargetUs(now,now-7000,slot,false,now,0)==now;
        assert clock.relayTargetUs(now,now-30_000,slot,false,now,grid)==now;
        clock.reset();
        long due=clock.relayTargetUs(now,now-7000,slot,false,now,grid);
        assert clock.paced && due>now && due-now<=25_000 && due<=start+51_000+32_000;
        assert arrival.relaySlot(sample(4,start+911_000,49))==0 : "interruption";
        assert arrival.relaySlot(sample(6,start+918_000,82))==0 : "sequence gap";
        assert arrival.relaySlot(sample(7,start+920_000,982))==0 : "still desktop";
        assert arrival.relaySlot(new AvcFrame(new byte[]{1},true,960,624,8,start+923_000,1016))==0;
        arrival.reset();
        assert arrival.relaySlot(sample(9,start+926_000,1049))==0;
        for (int period:new int[]{6944,8333,16667}) {
            arrival.reset();
            clock.reset();
            long previous=0, adjusted=0, raw=0, total=0;
            int count=0;
            for (int i=0;i<900;i++) {
                long t=start+i*1_000_000L/30;
                long assembled=t+(i%2==0 ? 10_000 : 0);
                slot=arrival.relaySlot(sample(i+1,assembled,(int)((t-start)/1000)-199));
                long decoded=assembled+7_000;
                long pulse=start+(decoded-start)/period*period;
                long target=clock.relayTargetUs(decoded,assembled,slot,false,pulse,period);
                assert target>=decoded && target-decoded<=10_000 && target>=previous;
                if (i==0) assert target==decoded;
                if (clock.paced) count++;
                if (previous>0) {
                    adjusted+=Math.abs(target-previous-33_333);
                    raw+=10_000;
                    total+=target-previous;
                }
                previous=target;
            }
            assert count>=300 && adjusted<raw*0.75 : "no smoothing at "+period;
            assert Math.abs(total-899_000_000L/30)<=10_000 : "refresh rounding drift";
        }
    }

    private static void relayPair() {
        for (int period:new int[]{6944,8333,16667}) {
            AvcFrame.ArrivalClock arrival=new AvcFrame.ArrivalClock();
            AvcFrame.RenderClock clock=new AvcFrame.RenderClock();
            long base=5_000_000;
            for (int i=0;i<200;i++) {
                long assembled=base+i*66_666L;
                long now=assembled+5_000;
                long slot=arrival.relaySlot(sample(2*i+1,assembled,i*66));
                long first=clock.relayTargetUs(now,assembled,slot,true,now,period);
                assert first==now && !clock.separatedPair;
                slot=arrival.relaySlot(sample(2*i+2,assembled+500,i*66+33));
                long second=clock.relayTargetUs(now+500,assembled+500,slot,false,now,period);
                assert second-first>=period && second-(now+500)<=AvcFrame.RenderClock.RELAY_HOLD_US;
                assert clock.paced && clock.separatedPair;
                long third=clock.relayTargetUs(now+700,assembled+700,slot,true,now,period);
                assert third==second && !clock.separatedPair && !clock.paced;
            }
            clock.reset();
            assert clock.relayTargetUs(base,base-2000,0,false,base,period)==base;
            assert clock.relayTargetUs(base+100,base-30000,base+10000,false,base,period)==base+100;
            assert !clock.separatedPair;
        }
    }

    private static void relayOutputSpacing() {
        for (int period:new int[]{6944,8333,16667}) {
            AvcFrame.RenderClock clock=new AvcFrame.RenderClock();
            AvcFrame.ArrivalClock arrival=new AvcFrame.ArrivalClock();
            long start=8_000_000, last=0;
            int separated=0;
            // The second picture is still scheduled when the third exits
            // the codec. Never assign a shared timestamp if a slot remains.
            for (int i=0;i<300;i++) {
                long now=start+i*100_000L;
                for (int j=0;j<3;j++) {
                    long assembled=now+500*j, decoded=assembled+6000;
                    long slot=arrival.relaySlot(sample(i*3+j+1,assembled,i*100+33*j));
                    long due=clock.relayTargetUs(decoded,assembled,slot,2-j,decoded,period);
                    assert due>=decoded && due>=last && due-decoded<=25_000 && due-assembled<=32_000;
                    if (j==0) assert due==decoded;
                    if (j==2 && last>decoded && period<12_000) {
                        assert due-last>=period : "future predecessor collided";
                        separated++;
                    }
                    last=due;
                }
            }
            if (period<12_000) assert separated==300;
            clock.reset();
            assert clock.relayTargetUs(start,start-6000,0,0,start,period)==start;
            long bounded=clock.relayTargetUs(start+100,start-19_000,start+30_000,0,start,period);
            assert bounded<=start+13_000;
            clock.changeMode();
            assert clock.relayTargetUs(start+200,start,0,2,start,period)==bounded;
            assert clock.relayTargetUs(start+200_000,start+195_000,0,0,start,period)==start+200_000;
        }
    }

    private static void fastRelayClock() {
        long base=6_000_000;
        for (int period:new int[]{6944,8333,16667}) {
            AvcFrame.ArrivalClock a=new AvcFrame.ArrivalClock();
            AvcFrame.RenderClock c=new AvcFrame.RenderClock();
            long previous=0, jitter=0;
            for (int i=0;i<600;i++) {
                long t=base+i*1_000_000L/60;
                long assembled=t+(i%2==0 ? 9000 : 0);
                long slot=a.relaySlot(sample(i+1,assembled,(int)((t-base)/1000)-120),true);
                long now=assembled+4_000, pulse=base+(now-base)/period*period;
                long due=c.relayTargetUs(now,assembled,slot,0,pulse,period,true);
                assert due>=now && due>=previous && due-now<=16_667;
                if (i>0) jitter+=Math.abs(due-previous-16_667);
                previous=due;
            }
            assert jitter<599L*6_000 : "60 fps jitter at "+period+" us: "+jitter;
            assert Math.abs(previous-base-4000-599_000_000L/60)<16_667;
            assert a.relaySlot(sample(601,base+11_000_000L,9897),true)==0;
            a.reset();
            c.changeMode();
            assert a.relaySlot(sample(602,base+12_000_000L,9930),false)==0;
            assert a.relaySlot(sample(603,base+12_001_000L,9963),false)==base+12_026_000L;
        }
        AvcFrame.Pending q=new AvcFrame.Pending(true);
        for (int n=1;n<=8;n++) assert !q.offer(new AvcFrame(new byte[256],n==1,960,624,n,n*500),true);
        assert q.peak==8 && q.relayExtra==2;
        assert q.offer(new AvcFrame(new byte[256],false,960,624,9,4500),true);
        assert q.empty() && q.overflows==1 && q.capacityOverflows==1 && q.waitOverflows==0;
    }

    private static void relayBurst() {
        AvcFrame.Pending q = new AvcFrame.Pending(true);
        for (int n=1;n<=12;n++) {
            assert !q.offer(new AvcFrame(new byte[2048],n==1,960,624,n,1000L*n));
        }
        assert q.peak==12 && q.relayExtra==6 && q.overflows==0;
        for (int n=1;n<=12;n++) assert q.poll().number==n;
        assert q.empty();
        // A seventh picture is not enough to reset a good chain. Size,
        // sequence, format, burst duration and count all remain hard caps.
        for (int limit=0;limit<=6;limit++) {
            q = new AvcFrame.Pending(limit!=6);
            int count=limit==5 ? 12 : 6;
            for (int n=1;n<=count;n++) {
                int number=limit==4 && n==3 ? n+1 : n;
                assert !q.offer(new AvcFrame(new byte[2048],n==1,960,624,number,n*500));
            }
            int size=limit==0 ? 20481 : 2048;
            int width=limit==1 ? 800 : 960;
            int number=limit==2 ? count+2 : count+1;
            long us=limit==3 ? 12500 : 7000;
            assert q.offer(new AvcFrame(new byte[size],false,width,624,number,us));
            assert q.empty() && q.overflows==1 && q.dropped==count+1;
            assert !q.offer(new AvcFrame(new byte[500],false,960,624,30,13000)) && q.empty();
            assert !q.offer(new AvcFrame(new byte[500],true,960,624,31,14000)) && q.poll().number==31;
        }
    }

    private static AvcFrame.Pending sixPredictions(int bytes) {
        AvcFrame.Pending q = new AvcFrame.Pending(true);
        assert !q.offer(new AvcFrame(new byte[8],true,960,624,1,10_000),true);
        assert q.poll().key;
        for (int n=2;n<=7;n++)
            assert !q.offer(new AvcFrame(new byte[bytes],false,960,624,n,38_000+n*1000),true);
        return q;
    }

    private static void udpBurst() {
        int size = 12*1024;
        AvcFrame seventh = new AvcFrame(new byte[size],false,960,624,8,51_998);
        AvcFrame eighth = new AvcFrame(new byte[size],false,960,624,9,51_999);
        AvcFrame.Pending q = sixPredictions(size);
        q.submitted(10_000,20_000);
        assert !q.offer(seventh,true) && !q.offer(eighth,true);
        assert q.expanded==2 && q.relayExtra==2 && q.peak==8 && q.bridged==0;
        for (int n=2;n<=9;n++) assert q.poll().number==n;
        assert q.empty() && q.dropped==0;

        q = sixPredictions(size);
        q.submitted(10_000,20_000);
        assert !q.offer(seventh,true);
        assert q.offer(new AvcFrame(new byte[size+1],false,960,624,9,51_999),true);
        assert q.empty() && q.dropped==8 && q.expanded==1 && q.capacityOverflows==1;
        assert q.overflowBytes==96*1024+1 && q.overflowSpanUs==11_999 && q.recentOverflows==1;
        assert !q.offer(eighth,true) && q.empty() : "overflow invalidates the reference chain";

        q = sixPredictions(4096);
        for (int n=8;n<=9;n++)
            assert !q.offer(new AvcFrame(new byte[4096],false,960,624,n,49_000),true);
        assert q.expanded==0 && q.peak==8 : "32 KiB still needs no recent output";
        q.submitted(10_000,20_000);
        assert q.offer(new AvcFrame(new byte[8],false,960,624,10,50_000),true) : "never a ninth";

        q = sixPredictions(size);
        q.submitted(9_999,20_000);
        assert q.offer(seventh,true) && q.quietOverflows==1 : "output predates current key";
        q = sixPredictions(size);
        q.submitted(10_000,19_998);
        assert q.offer(seventh,true) && q.quietOverflows==1 : "32 ms old output";
        q = sixPredictions(size);
        q.submitted(10_000,25_000);
        assert q.offer(seventh,false) && q.expanded==0 : "ordered fallback stays at 32 KiB";
        assert q.overflowBytes==0 && q.overflowSpanUs==0 && q.recentOverflows==0 && q.quietOverflows==0;

        for (AvcFrame invalid : new AvcFrame[]{
                new AvcFrame(new byte[size],false,960,624,8,52_000),
                new AvcFrame(new byte[size],false,800,624,8,51_999),
                new AvcFrame(new byte[size],false,960,624,9,51_999),
                new AvcFrame(new byte[size],false,960,624,8,44_999)}) {
            q = sixPredictions(size);
            q.submitted(10_000,25_000);
            assert q.offer(invalid,true) && q.empty() && q.expanded==0;
            assert q.recentOverflows==1 && q.overflowBytes==7*size;
        }
    }

    private static AvcFrame.Pending partialBurst(boolean relay) {
        AvcFrame.Pending q = new AvcFrame.Pending(relay);
        assert !q.offer(new AvcFrame(new byte[8],true,960,624,1,30_000),true);
        assert q.poll().key;
        for (int n=2;n<=4;n++)
            assert !q.offer(new AvcFrame(new byte[24*1024],false,960,624,n,38_000+n*1000),true);
        return q;
    }

    private static void udpBridge() {
        AvcFrame fourth = new AvcFrame(new byte[24*1024],false,960,624,5,52_000);
        AvcFrame.Pending q = partialBurst(true);
        q.submitted(30_000,35_000);
        assert !q.offer(fourth,true) && q.bridged==1 && q.burstFrames==1;
        for (int n=2;n<=5;n++) assert q.poll().number==n;
        assert q.empty() && q.dropped==0 && q.overflows==0;

        q = partialBurst(true);
        q.submitted(30_000,32_000);
        assert !q.offer(new AvcFrame(new byte[8],false,960,624,5,63_999),true);
        assert q.poll().number==2;
        assert q.offer(new AvcFrame(new byte[8],false,960,624,6,63_999),true)
                : "one completion cannot pay for two late fourth frames";
        assert q.bridged==1 && q.dropped==4 && q.waitOverflows==1 && q.capacityOverflows==0;
        assert q.recentOverflows==1 && q.quietOverflows==0 : "spent bridge still had recent output";
        assert !q.offer(fourth,true) && q.empty() : "dependents still need an IDR";

        q = partialBurst(true);
        q.submitted(30_000,35_000);
        assert !q.offer(fourth,true);
        q.submitted(35_000,52_001);
        assert q.offer(new AvcFrame(new byte[8],false,960,624,6,52_002),true) : "no fifth late picture";
        assert q.empty() && q.dropped==5 && q.waitOverflows==1;

        for (int limit=0;limit<=7;limit++) {
            q = partialBurst(limit!=0);
            if (limit!=1) q.submitted(limit==2 ? 29_999 : 30_000,limit==3 ? 30_000 : 35_000);
            int width = limit==4 ? 800 : 960;
            int number = limit==5 ? 6 : 5;
            int size = 24*1024+(limit==6 ? 1 : 0);
            long arrival = limit==3 ? 62_000 : limit==7 ? 64_000 : 52_000;
            assert q.offer(new AvcFrame(new byte[size],false,width,624,number,arrival),true) : limit;
            assert q.bridged==0 && q.empty() && q.waitOverflows==1 && q.overflows==1;
        }
        q = partialBurst(true);
        q.submitted(30_000,35_000);
        assert q.offer(fourth,false) : "ordered fallback keeps its existing deadline";
        q = partialBurst(true);
        q.submitted(30_000,35_000);
        for (int n=5;n<=7;n++)
            assert !q.offer(new AvcFrame(new byte[8],n==5,960,624,n,45_000),true);
        assert q.offer(new AvcFrame(new byte[8],false,960,624,8,60_000),true)
                : "new IDR invalidates prior progress";
        assert q.waitOverflows==1 && q.bridged==0;
    }

    private static void afterRadioGap() {
        // Match the observed 43,656-byte, 1,804 us burst after >32 ms
        // without codec output. Out-of-order references must never qualify.
        for (int test=0;test<=7;test++) {
            AvcFrame.Pending q = new AvcFrame.Pending(true);
            assert !q.offer(new AvcFrame(new byte[8],true,960,624,1,10_000),true);
            assert q.poll().number==1;
            q.submitted(10_000,20_000,test==1 ? 0 : test==2 ? 2 : 1);
            int bytes = test==3 ? 65537 : 43656;
            long end = test==4 ? 140_000 : 81_804;
            long span = test==5 ? 4_000 : 1_804;
            for (int n=0;n<7;n++) {
                int size = bytes/7 + (n==6 ? bytes%7 : 0);
                int number = n+2+(test==6 ? 1 : 0);
                boolean dropped = q.offer(new AvcFrame(new byte[size],false,960,624,number,
                        end-span+n*span/6),test!=7);
                assert dropped==(test!=0 && n==6) : test;
            }
            if (test==0) {
                assert q.idleExpanded==1 && q.overflows==0;
                assert !q.offer(new AvcFrame(new byte[65536-bytes],false,960,624,9,end+1),true);
                assert q.idleExpanded==2 && q.size()==8;
                for (int n=2;n<=9;n++) assert q.poll().number==n;
            } else assert q.empty() && q.idleExpanded==0 && q.overflows==1;
        }
    }

    private static void fastBacklog() {
        for (long tick : new long[]{8333,11111,16667}) {
            AvcFrame.RenderClock c = new AvcFrame.RenderClock();
            c.cadence(tick);
            long assembled=1_000_000, slot=assembled+tick, now=assembled+tick-500;
            long due=c.relayTargetUs(now,assembled,slot,1,now,8333,true);
            assert due>=now && due<=assembled+tick : "decode time counts against a busy frame's budget";
            now+=1000;
            assert c.relayTargetUs(now,assembled,slot,1,now,8333,true)==now;
            assert !c.paced : "no extra hold after a full tick";
            assert c.relayTargetUs(now,assembled,slot,0,now,8333,true)>now
                    : "keep normal smoothing with no successor";
        }
    }

    private static void highRefresh() {
        for (int hz:new int[]{120,90,60}) for (int grid:new int[]{6944,8333}) {
            for (boolean relay:new boolean[]{false,true}) {
                AvcFrame.SourceClock source = new AvcFrame.SourceClock();
                AvcFrame.ArrivalClock arrival = new AvcFrame.ArrivalClock();
                AvcFrame.RenderClock render = new AvcFrame.RenderClock();
                long start = 18_000_000, last = 0, first = 0;
                int expected = Math.round(1_000_000f/hz);
                for (int i=0;i<=620;i++) {
                    long elapsed = i*1_000_000L/hz;
                    long assembled = start+elapsed+(i%2==0 ? 900 : -900);
                    AvcFrame f = sample(i+1,assembled,(int)(elapsed/1000)-30);
                    long tick = source.observe(f);
                    if (i>=6) assert tick==expected : "wrong source cadence "+hz;
                    arrival.cadence(tick);
                    render.cadence(tick);
                    long slot = relay ? arrival.relaySlot(f,true) : arrival.slot(f);
                    long now = assembled+4500;
                    long pulse = start+(now-start)/grid*grid;
                    long due = relay ? render.relayTargetUs(now,assembled,slot,0,pulse,grid,true)
                                     : render.steadyTargetUs(now,assembled,slot,0,pulse,grid);
                    assert due>=now && due>=last : "backward release";
                    if (i==20) first = due;
                    if (i>20) {
                        assert due-now<=tick : "excessive hold at "+hz+" fps";
                        assert due>last : "two frames assigned the same deadline";
                    }
                    last = due;
                }
                assert Math.abs(last-first-600_000_000L/hz)<2*expected : "source drift";
                assert source.observe(sample(625,last+400_000,41))==16_667 : "reset on discontinuity";
            }
        }
        AvcFrame.SourceClock rate = new AvcFrame.SourceClock();
        for (int i=0;i<=12;i++) {
            int ms = i<=6 ? i*1000/120 : 50+(i-6)*1000/30;
            long tick = rate.observe(sample(i+1,1_000_000+i*100,ms));
            if (i==6) assert tick==8333;
            if (i==12) assert tick==16667 : "do not impose 120 fps on a slow source";
        }
    }

    public static void main(String[] args) {
        afterRadioGap();
        fastBacklog();
        highRefresh();
        fastRelayClock();
        udpBridge();
        udpBurst();
        relayBurst();
        relayClock();
        relayPair();
        relayOutputSpacing();
        arrivalClock();
        steadyClock();
        refreshAlignment();
        renderClock();
        // Mixed start code lengths, emulation prevention byte, AUD and SEI.
        AvcFrame.Config a = parse(0,0,1,9,16, 0,0,0,1,103,100,0,0,3,1,5,
                0,0,1,104,42, 0,0,1,6,42, 0,0,0,1,101,22);
        assert a!=null && a.offset==26;
        assert Arrays.equals(a.sps,new byte[]{0,0,0,1,103,100,0,0,3,1,5});
        assert Arrays.equals(a.pps,new byte[]{0,0,0,1,104,42});
        assert a.same(parse(0,0,1,103,100,0,0,3,1,5, 0,0,1,104,42, 0,0,1,101,22));
        assert !a.same(parse(0,0,1,103,100,0,0,3,1,6, 0,0,1,104,42, 0,0,1,101,22));
        assert parse(0,0,1,103,100, 0,0,1,104,42, 0,0,1,65,22)==null;
        assert parse(0,0,1,103,100, 0,0,1,104,42, 0,0,1,101)==null;
        assert parse(0,0,1,104,42, 0,0,1,101,22)==null;
        assert parse(0,0,1,103,100, 0,0,1,101,22)==null;
        assert parse(0,0,0,1)==null;
        assert parse()==null;

        AvcFrame i = new AvcFrame(new byte[]{1},true,1280,720,1,0);
        AvcFrame p = new AvcFrame(new byte[]{2},false,1280,720,2,1000);
        AvcFrame.Pending q = new AvcFrame.Pending();
        assert !q.offer(p) && q.empty();
        assert !q.offer(i) && !q.offer(p) && q.poll()==i && q.poll()==p;
        assert !q.offer(p) && !q.offer(p) && !q.offer(p);
        AvcFrame late = new AvcFrame(new byte[]{3},false,1280,720,5,13000);
        assert q.offer(late) && q.empty() && q.overflows==1;
        assert !q.offer(p) && q.empty();
        assert !q.offer(i) && !q.offer(p) && !q.offer(i) && q.poll()==i && q.empty();
        q.reset();
        assert !q.offer(p) && q.empty() && q.dropped==9;
        assert !q.offer(i);
        for (int n=0;n<5;n++) assert !q.offer(p);
        assert q.burstFrames==3 && q.poll()==i;
        for (int n=0;n<5;n++) assert q.poll()==p;
        assert q.empty() && q.dropped==9;
        for (int n=0;n<6;n++) assert !q.offer(p);
        assert q.offer(p) && q.overflows==2 && q.empty();
        assert !q.offer(p) && q.empty();
        assert !q.offer(i) && q.poll()==i;
        decoderProgress();
        System.out.println("AvcFrameTest passed");
    }
}
