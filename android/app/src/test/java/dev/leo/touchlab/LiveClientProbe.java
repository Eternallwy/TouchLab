package dev.leo.touchlab;

import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

import static dev.leo.touchlab.LiveClient.*;

/** JVM → local Mac preview harness. Invitation via stdin only. Never packaged in the APK. */
public final class LiveClientProbe implements LiveClient.Listener {
    private static final class Point {
        final int ms, phase;
        final float value;
        Point(int ms, int phase, float value) {
            this.ms = ms;
            this.phase = phase;
            this.value = value;
        }
    }

    private final LiveClient client = new LiveClient(this);
    private final CountDownLatch ready = new CountDownLatch(1), done = new CountDownLatch(1);
    private volatile CountDownLatch terminal;
    private volatile String failure, result;
    private volatile float position;
    private volatile boolean closing;
    private final List<Integer> replies = Collections.synchronizedList(new ArrayList<>());

    @Override public void onState(int state, String info, int rttMs, boolean live, float remoteProgress) {
        if (live || state == CLOSED) {
            if (!closing) failure = live ? "探针仅允许预演" : info;
            client.close();
            ready.countDown();
            if (terminal != null) terminal.countDown();
            if (state == CLOSED) done.countDown();
        } else if (state == CONNECTED) {
            ready.countDown();
            if (rttMs >= 0) replies.add(rttMs);
            if (COMPLETED.equals(info) || RETRACTED.equals(info) || ABORTED.equals(info)) {
                position = remoteProgress;
                result = info;
                terminal.countDown();
            }
        }
    }

    private void check(boolean condition, String problem) {
        if (failure != null) throw new AssertionError(failure);
        if (!condition) throw new AssertionError(problem);
    }

    private void play(String label, int axis, List<Point> trace,boolean touches) throws Exception {
        terminal = new CountDownLatch(1);
        result = null;
        replies.clear();
        LiveMotion pad = new LiveMotion(client::motion);
        long origin = System.nanoTime();
        for (Point p : trace) {
            long delay = TimeUnit.MILLISECONDS.toNanos(p.ms) + origin - System.nanoTime();
            if (delay > 0) TimeUnit.NANOSECONDS.sleep(delay);
            check(result == null,"手势提前结束");
            if (!touches) {
                client.motion(p.phase,axis,p.value);
            } else if (p.phase == BEGIN) {
                for (int i=1;i<=GestureEngine.SWIPE_FINGERS;i++)
                    pad.event(i==1 ? GestureEngine.Action.DOWN : GestureEngine.Action.ADD,
                            0,0,i,i,500,300,1000,640);
            } else {
                float x = 500 + (axis == HORIZONTAL ? p.value*280 : 0);
                float y = 300 + (axis == VERTICAL ? p.value*220 : 0);
                if (p.phase == UPDATE) {
                    pad.event(GestureEngine.Action.MOVE,p.ms,p.ms,0,GestureEngine.SWIPE_FINGERS,x,y,1000,640);
                } else {
                    for (int i=GestureEngine.SWIPE_FINGERS;i>=1;i--) {
                        pad.event(i==1 ? GestureEngine.Action.UP : GestureEngine.Action.REMOVE,
                                p.ms,p.ms,i,i,x,y,1000,640);
                        x = 400; y = 200; // Remaining contacts cannot move the terminal point.
                    }
                }
            }
        }
        check(terminal.await(2,TimeUnit.SECONDS),"未得到终点确认");
        Point last = trace.get(trace.size()-1);
        check((last.phase==END ? COMPLETED : RETRACTED).equals(result),"终止状态不匹配");
        check(Math.abs(position-last.value) <= .000011f,"终点不匹配");
        List<Integer> samples = new ArrayList<>(replies);
        Collections.sort(samples);
        check(samples.size() >= 2,"缺少活动帧回执");
        int p95 = samples.get((int)Math.ceil(samples.size()*.95)-1);
        System.out.printf("PASS   %s · %d ms · %d 回执 · RTT 中位 %d ms / P95 %d ms · 终点 %.3f%% · %s%n",
                label,last.ms,samples.size(),samples.get(samples.size()/2),p95,100f*position,result);
    }

    private static List<Point> sample(float destination, boolean back) {
        List<Point> trace = new ArrayList<>();
        trace.add(new Point(0,BEGIN,0));
        for (int n=1;n<=25;n++) trace.add(new Point(8*n,UPDATE,destination*n/25));
        if (back) {
            for (int n=1;n<=25;n++) trace.add(new Point(1200+8*n,UPDATE,destination*(25-n)/25));
            trace.add(new Point(1410,CANCEL,0));
        } else trace.add(new Point(210,END,destination));
        return trace;
    }

    private static List<Point> parse(Path file) throws Exception {
        if (Files.size(file) > 524288) throw new IllegalArgumentException("轨迹过大");
        List<Point> trace = new ArrayList<>();
        int last = -1;
        boolean ended = false;
        for (String row : Files.readAllLines(file,StandardCharsets.UTF_8)) {
            String[] f = row.split("\t",-1);
            if (ended || f.length != 3 || trace.size() >= 16384) throw new IllegalArgumentException("轨迹无效");
            int phase;
            switch (f[1]) {
                case "begin": phase = BEGIN; break;
                case "update": phase = UPDATE; break;
                case "end": phase = END; ended = true; break;
                case "cancel": phase = CANCEL; ended = true; break;
                default: throw new IllegalArgumentException("阶段无效");
            }
            int ms = Integer.parseInt(f[0]);
            float value = Float.parseFloat(f[2]);
            if (ms <= last || ms >= 30000 || !Float.isFinite(value) || Math.abs(value) > 1
                    || (phase==BEGIN) != trace.isEmpty() || (phase==BEGIN && (ms != 0 || value != 0))
                    || (phase==END && Math.abs(value)<.5f)) throw new IllegalArgumentException("轨迹点无效");
            trace.add(new Point(ms,phase,value));
            last = ms;
        }
        if (!ended || trace.size()<3) throw new IllegalArgumentException("缺少终点或移动");
        return trace;
    }

    private void run(String invite, String[] files) throws Exception {
        if (!new LiveWire.Invite(invite).peer.getAddress().isLoopbackAddress())
            throw new IllegalArgumentException("仅允许本机回环预演");
        client.connect(invite);
        try {
            check(ready.await(8,TimeUnit.SECONDS),"未获预演确认");
            if (files.length == 0) {
                play("三指向左",HORIZONTAL,sample(-1,false),true);
                play("三指向右",HORIZONTAL,sample(1,false),true);
                play("半程停留一秒后回拉",HORIZONTAL,sample(-.55f,true),true);
                play("三指向上",VERTICAL,sample(-.85f,false),true);
                play("三指向下",VERTICAL,sample(.68f,false),true);
            } else {
                for (String file : files) {
                    Path path = Paths.get(file);
                    play(path.getFileName().toString(),HORIZONTAL,parse(path),false);
                }
            }
        } finally {
            closing = true;
            client.close();
            if (!done.await(2,TimeUnit.SECONDS)) throw new AssertionError("客户端尚未退出");
        }
    }

    public static void main(String[] args) throws Exception {
        try (BufferedReader in = new BufferedReader(new InputStreamReader(System.in,StandardCharsets.US_ASCII))) {
            new LiveClientProbe().run(in.readLine(),args);
        }
    }
}
