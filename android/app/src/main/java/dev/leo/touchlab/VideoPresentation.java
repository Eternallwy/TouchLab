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

    static int[] fit(int sourceWidth, int sourceHeight, int viewWidth, int viewHeight) {
        double scale = Math.min((double)viewWidth/sourceWidth,(double)viewHeight/sourceHeight);
        return new int[] { Math.max(1,(int)Math.round(scale*sourceWidth)),
                Math.max(1,(int)Math.round(scale*sourceHeight)) };
    }
}
