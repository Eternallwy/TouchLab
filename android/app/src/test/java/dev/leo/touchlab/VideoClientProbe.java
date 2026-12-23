package dev.leo.touchlab;

import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.ArrayList;
import java.util.Collections;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import static dev.leo.touchlab.LiveClient.*;

/** Synthetic video plus two concurrent three-contact traces. Only local preview, never real input. */
public final class VideoClientProbe implements LiveClient.Listener, VideoClient.Listener {
    private final LiveClient gestures = new LiveClient(this);
    private final CountDownLatch connected = new CountDownLatch(1), done = new CountDownLatch(1);
    private final CountDownLatch switched = new CountDownLatch(1);
    private final ArrayList<Integer> replies = new ArrayList<>();
    private volatile CountDownLatch terminal = new CountDownLatch(1);
    private volatile String failure, result;
    private volatile float position;
    private volatile boolean closing;
    private final long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(12);
    private VideoClient video;
    private int state, epoch, display, count, firstEpoch, firstDisplay, previous;
    private int frames, predicted;
    private byte[] firstKey;

    @Override public void onState(int state, String info, int rtt, boolean live, float remoteProgress) {
        if (live || state == CLOSED) {
            if (!closing) fail(live ? "仅允许本机预演" : info);
            if (state == CLOSED) done.countDown();
        } else if (state == CONNECTED) {
            connected.countDown();
            if (ACTIVE_ACK.equals(info)) replies.add(rtt);
            if (COMPLETED.equals(info) || RETRACTED.equals(info) || ABORTED.equals(info)) {
                position = remoteProgress;
                result = info;
                terminal.countDown();
            }
        }
    }

    @Override public void onStatus(int next, int index, int displays, int id) {
        state = next;
        if (epoch != id) previous = 0;
        epoch = id;
        display = index;
        count = displays;
    }

    @Override public void onFrame(byte[] data, boolean key, int width, int height, int id, int frame, int sentMs) {
        if (state != 1 || id != epoch || frame <= previous || (!key && frame != previous+1)
                || (previous == 0 && !key)) {
            fail("未确认的显示器或非连续的视频帧");
            return;
        }
        previous = frame;
        frames++;
        if (!key) predicted++;
        if (firstKey == null) {
            if (Boolean.getBoolean("touchlab.burst") && (frame != 1 || video.recovered() != 3)) {
                fail("连续三包丢失后未在第一帧完成三片修复");
                return;
            }
            if (new AvcFrame(data,true,width,height).config()==null) {
                fail("首个 IDR 缺少有效 SPS/PPS");
                return;
            }
            firstKey = data;
        }
        if (firstEpoch == 0 && frames >= 3 && video.recovered() > 0 && count > 1) {
            firstEpoch = epoch;
            firstDisplay = display;
            video.switchDisplay();
        } else if (firstEpoch > 0 && epoch > firstEpoch && key && display != firstDisplay) {
            switched.countDown();
        }
    }

    private void fail(String message) {
        failure = message;
        gestures.close();
        connected.countDown();
        terminal.countDown();
        switched.countDown();
    }

    private void check(boolean ok, String message) {
        if (failure != null) throw new AssertionError(failure);
        if (!ok) throw new AssertionError(message);
    }

    private void await(CountDownLatch event, String message) throws InterruptedException {
        check(event.await(deadline-System.nanoTime(),TimeUnit.NANOSECONDS),message);
    }

    private void trace(boolean back) throws InterruptedException {
        result = null;
        terminal = new CountDownLatch(1);
        LiveMotion pad = new LiveMotion(gestures::motion);
        for (int i=1;i<=GestureEngine.SWIPE_FINGERS;i++) pad.event(i==1 ? GestureEngine.Action.DOWN : GestureEngine.Action.ADD,
                0,0,i,i,500,300,1000,640);
        float x = 500;
        long start = System.nanoTime();
        for (int step=1;step<=80;step++) {
            int ms = step*12;
            long delay = TimeUnit.MILLISECONDS.toNanos(ms)+start-System.nanoTime();
            if (delay > 0) TimeUnit.NANOSECONDS.sleep(delay);
            check(result == null,"三指滑动提前结束");
            float progress = back ? .60f*Math.min(step,80-step)/40f : -.72f*Math.min(step,30)/30f;
            x = 500 + progress*280;
            if (back || step<=30) pad.event(GestureEngine.Action.MOVE,ms,ms,0,GestureEngine.SWIPE_FINGERS,x,300,1000,640);
        }
        for (int i=GestureEngine.SWIPE_FINGERS;i>=1;i--) pad.event(i==1 ? GestureEngine.Action.UP : GestureEngine.Action.REMOVE,
                961,961,i,i,x,300,1000,640);
        await(terminal,"三指滑动缺少终点回执");
        check((back ? RETRACTED : COMPLETED).equals(result)
                && Math.abs(position-(back ? 0f : -.72f)) < .000011f,"三指滑动终点错误");
    }

    private void run(String invitation, String[] args) throws Exception {
        if (args.length > 1 || !"127.0.0.1".equals(new LiveWire.Invite(invitation).peer.getAddress().getHostAddress()))
            throw new IllegalArgumentException("仅允许本机回环预演");
        gestures.connect(invitation);
        try {
            await(connected,"未获预演确认");
            video = gestures.video(this);
            check(video != null,"Mac 没有提供视频端口");
            video.viewport(2880,1800,144f);
            video.start();
            trace(false);
            trace(true);
            if (!switched.await(deadline-System.nanoTime(),TimeUnit.NANOSECONDS))
                throw new AssertionError("未完成丢包恢复和显示器切换，状态 " + state + "，代次 "
                        + epoch + "，显示器 " + (display+1) + "/" + count + "，" + video.report());
        } finally {
            closing = true;
            gestures.close();
            done.await(Math.max(0,deadline-System.nanoTime()),TimeUnit.NANOSECONDS);
        }
        check(done.getCount() == 0 && replies.size() >= 2 && firstKey != null,"未收到手势回执或首帧");
        if (args.length > 0) Files.write(Paths.get(args[0]),firstKey);
        Collections.sort(replies);
        System.out.printf("PASS   视频组帧 %d 帧，预测帧 %d，首个 IDR %d 字节，已纠错并切屏。%s%n"
                        + "       三指横滑 −72%% 停留 600 ms 提交，+60%% 回拉取消。%d 次回执，RTT 中位 %d ms / P95 %d ms%n",
                frames,predicted,firstKey.length,video.report(),replies.size(),replies.get(replies.size()/2),
                replies.get((int)Math.ceil(replies.size()*.95)-1));
    }

    public static void main(String[] args) throws Exception {
        try (BufferedReader in = new BufferedReader(new InputStreamReader(System.in,StandardCharsets.US_ASCII))) {
            new VideoClientProbe().run(in.readLine(),args);
        }
    }
}
