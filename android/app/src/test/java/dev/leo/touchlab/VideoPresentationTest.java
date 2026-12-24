package dev.leo.touchlab;

import static dev.leo.touchlab.VideoPresentation.Mode.*;

public final class VideoPresentationTest {
    private static void staticPicture() {
        VideoPresentation p = new VideoPresentation();
        assert p.mode()==GESTURES;
        assert p.status(0,1) && p.mode()==GESTURES;
        assert p.status(1,2) && p.mode()==WAITING;
        int first = p.token();
        assert p.accepts(2) && p.presented(first);
        for (int i=0;i<600;i++) {
            assert !p.status(1,2);
            assert p.mode()==PICTURE && p.token()==first;
        }
        // A codec retry can retain the same display, never the white motion panel.
        for (int i=0;i<20;i++) {
            int old = p.token();
            p.restart(true);
            assert p.mode()==RECOVERING;
            assert !p.presented(old) && p.mode()==RECOVERING;
            assert p.presented(p.token()) && p.mode()==PICTURE;
        }
        p.restart(false);
        assert p.mode()==WAITING;
        p.restart(true);
        assert p.mode()==WAITING;
    }

    private static void rotations() {
        VideoPresentation p = new VideoPresentation();
        p.status(1,8);
        int initial = p.token();
        assert p.presented(initial);
        // Redmi Note 14 Pro+, including the 130 px cutout inset. A landscape
        // display of the built-in Mac screen must use the entire height.
        int[][] redmi = {{1220,2582,1220,792},{2712,1220,1880,1220},
                         {2582,1220,1880,1220},{1220,2582,1220,792}};
        for (int[] bounds : redmi) {
            int[] fit = VideoPresentation.fit(1920,1246,bounds[0],bounds[1]);
            assert fit[0]==bounds[2] && fit[1]==bounds[3];
        }
        for (int i=0;i<24;i++) {
            boolean portrait = i%2==0;
            int width = portrait ? 1800 : 2880, height = portrait ? 2880 : 1800;
            int[] box = VideoPresentation.fit(1920,1246,width,height);
            assert box[0]<=width && box[1]<=height && (box[0]==width || box[1]==height);
            assert Math.abs(box[0]*1246.0/1920-box[1])<1;
            assert p.token()==initial && p.mode()==PICTURE && p.accepts(8);
        }
        // A vendor may also replace the surface. A late presentation for the
        // previous holder must not uncover the new one.
        p.restart(false);
        int lost = p.token();
        p.restart(false);
        assert p.mode()==WAITING && p.accepts(8);
        assert !p.presented(lost) && !p.presented(initial);
        assert p.presented(p.token()) && p.mode()==PICTURE;
    }

    private static void switching() {
        VideoPresentation p = new VideoPresentation();
        p.status(1,3);
        int first = p.token();
        assert p.presented(first);
        // No fresh echo. Cover immediately, even if the same epoch returns.
        assert p.status(2,3) && p.mode()==WAITING;
        assert !p.accepts(3) && !p.presented(first) && !p.presented(p.token());
        assert p.status(1,3) && p.mode()==WAITING;
        assert !p.presented(first) && p.presented(p.token());
        p.restart(true);
        int recovery = p.token();
        assert p.status(1,4) && p.mode()==WAITING && !p.accepts(3);
        assert !p.presented(recovery) && p.accepts(4) && p.presented(p.token());
        int second = p.token();
        assert p.status(2,0) && p.mode()==WAITING && !p.presented(second);
        assert p.status(0,5) && p.mode()==GESTURES && !p.presented(second);
    }

    private static void submissionRate() {
        VideoPresentation.SubmissionRate rate = new VideoPresentation.SubmissionRate();
        rate.start(1,640,2000);
        assert !rate.changed(640) && rate.changed(641);
        assert rate.sample(1,700,2999) == 0;
        assert rate.summary(1,1920,1080,2999).contains("采样中");
        assert rate.sample(1,730,3500) == 60;
        assert rate.summary(1,1920,1080,3500).equals("图像 1920×1080 · 送显 60 帧/秒");
        assert rate.summary(1,1920,1080,5500).contains("采样中");
        assert rate.summary(2,1920,1080,5500).equals("等待画面");
        // A screen change advances the generation without resetting the decoder counter.
        rate.start(2,812,5600);
        assert rate.sample(1,999,6600) == 0;
        assert rate.summary(2,1080,1920,6600).contains("采样中");
        assert rate.sample(2,842,6600) == 30;
        // Rotation can reuse a surface and generation. Never reuse a partial interval.
        rate.start(2,868,7000);
        assert rate.summary(2,1080,1920,7000).contains("采样中");
        assert rate.sample(2,868,8000) == 0;
        assert rate.summary(2,1080,1920,8000).equals("图像 1080×1920 · 送显 0 帧/秒");
        assert rate.sample(2,1,9000) == 0 && rate.summary(2,1080,1920,9000).contains("采样中");
        assert rate.summary(2,0,0,9000).equals("等待画面");
    }

    public static void main(String[] args) {
        staticPicture();
        rotations();
        switching();
        submissionRate();
        System.out.println("PASS   静态画面、等比转屏、显示区域重建、解码重试、超时遮蔽、切屏和送显帧率");
    }
}
