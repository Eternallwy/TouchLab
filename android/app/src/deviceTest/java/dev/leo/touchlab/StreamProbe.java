package dev.leo.touchlab;

import java.io.File;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/** Headless, preview-only test of the production subscription and H.264 receiver.
 * No Activity, input, decoder, display, wake lock, or retained frame contents. */
final class StreamProbe implements MeshSession.Listener, LiveClient.Listener, VideoClient.Listener {
    private final CountDownLatch prepared=new CountDownLatch(1), closed=new CountDownLatch(1);
    private final long start=now();
    private final StringBuilder events=new StringBuilder();
    private String local;
    private int videoPort;
    private LiveClient client;
    private VideoClient video;
    private boolean stopping, hasReference;
    private String failure="";
    private int frames, keys, invalid, epoch, lastNumber, beats, lastRtt=-1;
    private long ready=-1, first=-1, last=-1, lastBeat=-1, maxGap;

    private static long now() { return System.nanoTime()/1_000_000L; }
    private long elapsed() { return now()-start; }
    private void event(String text) {
        if (events.length()<5000) events.append("STREAM_").append(text).append(" at_ms=").append(elapsed()).append('\n');
    }

    @Override public synchronized void waiting() { event("MESH_UP"); }
    @Override public synchronized void ready(String invite,int port) {
        local=invite;
        videoPort=port;
        event("MESH_READY");
        prepared.countDown();
    }
    @Override public synchronized void failed(String reason) {
        if (!stopping) failure="mesh";
        event("MESH_STOP "+reason);
        prepared.countDown();
    }

    @Override public synchronized void onState(int state,String info,int rtt,boolean live,float ignored) {
        if (state==LiveClient.CLOSED) {
            if (!stopping) failure="closed";
            event("CLOSED "+info);
            closed.countDown();
            return;
        }
        if (stopping) return;
        if (live) { failure="unexpected_live"; return; }
        if (state==LiveClient.WAITING) { event("WAIT "+info); return; }
        if (state!=LiveClient.CONNECTED) return;
        if (LiveClient.RECOVERING.equals(info)) { event("RECOVERING"); return; }
        if (ready<0) {
            ready=elapsed();
            event("READY rtt_ms="+rtt);
            video=client.video(this);
            if (video==null) { failure="no_video_port"; return; }
            video.start();
            event("SUBSCRIBED");
            return;
        }
        if (LiveClient.RECOVERED.equals(info)) event("RECOVERED");
        lastBeat=elapsed();
        lastRtt=rtt;
        if (++beats==1) event("HEARTBEAT rtt_ms="+rtt);
    }

    @Override public synchronized void onStatus(int state,int index,int count,int id) {
        if (stopping) return;
        event("VIDEO state="+state+" epoch="+id);
        epoch=state==1 ? id : 0;
        hasReference=false;
    }

    @Override public synchronized void onFrame(byte[] bytes,boolean key,int w,int h,int id,int number,int sentMs) {
        if (stopping) return;
        // The Mac test fixture contains SPS/PPS + IDR or a four-byte-prefixed
        // non-IDR slice. VideoReorder has already checked every fragment.
        boolean fixture=(w==1920 && h==1246) || (w==960 && h==624);
        boolean valid=id==epoch && fixture && (key
                ? new AvcFrame(bytes,true,w,h).config()!=null
                : hasReference && number==lastNumber+1 && bytes.length>5
                && bytes[0]==0 && bytes[1]==0 && bytes[2]==0 && bytes[3]==1 && (bytes[4]&0x9f)==1);
        if (!valid) {
            if (invalid++==0) event("INVALID_FRAME");
            hasReference=false;
            video.requestKeyframe();
            return;
        }
        hasReference=true;
        lastNumber=number;
        if (key) keys++;
        long t=elapsed();
        if (frames++==0) {
            first=t;
            event("FIRST_FRAME idr="+key+" bytes="+bytes.length+" w="+w+" h="+h);
        } else maxGap=Math.max(maxGap,t-last);
        last=t;
    }

    boolean run(MeshSession mesh,File executable,File cache,String invite) throws Exception {
        MeshSession.Code code=new MeshSession.Code(invite);
        if (!code.relay443) throw new IllegalArgumentException();
        mesh.start(executable,cache,code);
        try {
            if (!prepared.await(code.startupSeconds()+3,TimeUnit.SECONDS) || local==null) {
                synchronized (this) { failure="mesh_not_ready"; }
                return false;
            }
            client=new LiveClient(this,videoPort,code.relay443);
            client.connect(local);
            long began=elapsed();
            for (;;) {
                synchronized (this) {
                    if (!failure.isEmpty()) return false;
                    long t=elapsed();
                    if (first>=0 && last-first>=15000 && beats>0 && t-lastBeat<2000 && t-last<1000
                            && !client.recovering() && hasReference) return true;
                    if (ready<0 && t-began>=15000) failure="ready_timeout";
                    else if (ready>=0 && first<0 && t-ready>=20000) failure="no_frame";
                    else if (first>=0 && t-first>=25000) failure="short_stream";
                    if (!failure.isEmpty()) return false;
                }
                Thread.sleep(40);
            }
        } finally {
            synchronized (this) { stopping=true; }
            try {
                if (client!=null) {
                    client.close();
                    closed.await(1500,TimeUnit.MILLISECONDS);
                }
            } finally { mesh.close(); }
        }
    }

    synchronized String report(boolean complete) {
        long t=elapsed();
        StringBuilder out=new StringBuilder(events);
        long lastReply=lastBeat<0 ? ready : lastBeat;
        out.append("STREAM_HEARTBEATS count=").append(beats).append(" last_ms=").append(lastBeat)
                .append(" age_ms=").append(lastBeat<0 ? -1 : t-lastBeat).append(" rtt_ms=").append(lastRtt).append('\n');
        out.append("STREAM_LAST_REPLY at_ms=").append(lastReply)
                .append(" age_ms=").append(lastReply<0 ? -1 : t-lastReply).append('\n');
        if (client!=null) out.append(client.connectionReport());
        if (video!=null) out.append(video.report()).append("STREAM_STATUS_AGE ms=").append(video.statusAge(now())).append('\n');
        out.append(complete ? "STREAM_DONE" : "STREAM_STOP").append(" frames=").append(frames)
                .append(" keys=").append(keys).append(" span_ms=").append(last-first)
                .append(" invalid=").append(invalid).append(" max_gap_ms=").append(maxGap)
                .append(" last_frame_age_ms=").append(last<0 ? -1 : t-last);
        if (!failure.isEmpty()) out.append(" cause=").append(failure);
        return out.append('\n').toString();
    }
}
