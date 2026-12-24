package dev.leo.touchlab;

/**
 * The remote view belongs to the share, not to a codec instance. LiveVideo
 * serializes transitions. The UI reads just one volatile snapshot per draw.
 */
final class VideoPresentation {
    enum Mode { GESTURES, WAITING, PICTURE, RECOVERING }

    private volatile Mode mode = Mode.GESTURES;
    private int state = -1, epoch;
    private volatile int token;

    Mode mode() { return mode; }
    int token() { return token; }
    boolean sharing() { return state == 1; }
    boolean accepts(int id) { return sharing() && epoch == id; }

    boolean status(int next, int id) {
        if (next == state && id == epoch) return false;
        state = next;
        epoch = id;
        token++;
        // A timeout or a display change must cover the previous image. The
        // gesture-only panel returns only on an explicit "not sharing" status.
        if (next == 0) mode = Mode.GESTURES;
        else if (next == 1 || mode != Mode.GESTURES) mode = Mode.WAITING;
        return true;
    }

    void restart(boolean sameSurfaceAndDisplay) {
        token++;
        if (mode == Mode.GESTURES) return;
        boolean retain = sameSurfaceAndDisplay && sharing()
                && (mode == Mode.PICTURE || mode == Mode.RECOVERING);
        mode = retain ? Mode.RECOVERING : Mode.WAITING;
    }

    boolean presented(int generation) {
        if (generation != token || !sharing()) return false;
        mode = Mode.PICTURE;
        return true;
    }

    // Decoder submissions are cumulative across screens. The codec render
    // receipt passed to LiveVideo confirms only the first frame of a target.
    static final class SubmissionRate {
        private int token, frames, fps = -1;
        private long sampledAt;

        void start(int generation,int submitted,long now) {
            token = generation;
            frames = submitted;
            sampledAt = now;
            fps = -1;
        }

        boolean changed(int submitted) { return submitted != frames; }

        int sample(int generation,int submitted,long now) {
            if (generation != token) return 0;
            long elapsed = now - sampledAt;
            if (elapsed < 1000) return 0;
            fps = submitted < frames ? -1 : Math.round((submitted - frames) * 1000f / elapsed);
            frames = submitted;
            sampledAt = now;
            return Math.max(0,fps);
        }

        String summary(int generation,int width,int height,long now) {
            if (generation != token || width <= 0 || height <= 0) return "等待画面";
            boolean fresh = fps >= 0 && now >= sampledAt && now - sampledAt < 2000;
            return "图像 "+width+"×"+height+" · 送显 "+(fresh ? fps+" 帧/秒" : "采样中");
        }
    }

    static int[] fit(int sourceWidth, int sourceHeight, int viewWidth, int viewHeight) {
        double scale = Math.min((double)viewWidth/sourceWidth,(double)viewHeight/sourceHeight);
        return new int[] { Math.max(1,(int)Math.round(scale*sourceWidth)),
                Math.max(1,(int)Math.round(scale*sourceHeight)) };
    }
}
