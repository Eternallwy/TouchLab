package dev.leo.touchlab;

/** Reducer shared by the display chooser, the first-render handshake and the input gate.
 * All callbacks run on the main thread except the small synchronized PTS lookup. */
final class ControlTarget {
    static final class Screen {
        final int token, width, height, x, y;
        final String name;
        Screen(int token, String name, int width, int height, int x, int y) {
            if (token <= 0 || name == null || name.length() > 40 || name.isEmpty()
                    || width <= 0 || height <= 0) throw new IllegalArgumentException();
            this.token = token;
            this.width = width;
            this.height = height;
            this.name = name;
            this.x = x;
            this.y = y;
        }
    }

    private Screen[] screens = new Screen[0];
    private int request, desired, epoch, visible, sent, tap, focus, nextEdit, lastEdit;
    private int renderedEpoch, renderedFrame, interruptedRequest, interruptedEpoch;
    private boolean target, ready, live, swipe, needsResume, inputPaused, held;
    private boolean verify, requested, checking, awaitingResult;

    int count() { return screens.length; }
    Screen at(int i) { return screens[i]; }
    Screen find(int token) {
        for (Screen item : screens) if (item.token == token) return item;
        return null;
    }
    int request() { return request; }
    int epoch() { return epoch; }
    int desired() { return desired; }
    int visible() { return visible; }
    boolean ready() { return ready; }
    boolean live() { return live; }
    boolean swipe() { return swipe; }
    boolean interrupted() { return interruptedRequest != 0; }
    boolean inputPaused() { return inputPaused; }
    boolean held() { return held; }
    boolean active() { return ready && live && !inputPaused && !interrupted(); }
    boolean canVerify() { return active() && verify && !swipe && !checking && !requested; }
    boolean requested() { return requested; }
    boolean checking() { return checking; }
    boolean awaitingResult() { return awaitingResult; }
    int tap() { return tap; }
    int focus() { return focus; }
    int outstanding() { return nextEdit - lastEdit; }

    boolean offer(Screen[] entries,int revision,boolean control) {
        if (entries.length == 0 || entries.length > 32) throw new IllegalArgumentException();
        if (revision < epoch) return false;
        for (int i=0; i<entries.length; ++i) for (int j=0; j<i; ++j)
            if (entries[i].token == entries[j].token) throw new IllegalArgumentException();
        screens = entries.clone();
        epoch = revision;
        live = control;
        desired = visible = interruptedRequest = interruptedEpoch = 0;
        suspend();
        return true;
    }

    void suspend() {
        ready = target = swipe = needsResume = inputPaused = held = false;
        verify = requested = checking = awaitingResult = false;
        sent = 0;
        blur();
    }

    // Missing a control echo invalidates the touch and editor, not the
    // authenticated picture. A new echo cannot revive either old input.
    void pauseInput() {
        if (!active()) return;
        inputPaused = true;
        blur();
    }

    // Only an ordered host update for a confirmed control target can lift
    // this hold. A normal swipe permission update or UDP echo cannot.
    boolean hold(int id,int token,int generation,boolean control,boolean gestures,boolean next) {
        return hold(id,token,generation,control,gestures,next,false,false);
    }

    boolean hold(int id,int token,int generation,boolean control,boolean gestures,boolean next,
                 boolean allowVerify,boolean trial) {
        if (!ready || !live || !control || interrupted() || id != request || generation != epoch
                || token != desired || token != visible || held == next) return false;
        if (next) pauseInput();
        held = next;
        swipe = gestures;
        if (held) verify = requested = false;
        else verification(allowVerify,trial);
        return true;
    }

    boolean resumeInput(int generation,boolean validPicture,boolean freshControl) {
        if (!inputPaused || held || !ready || !live || interrupted() || visible != desired
                || generation != epoch || !validPicture || !freshControl) return false;
        inputPaused = false;
        return true;
    }

    void interrupt() {
        if (desired == 0 || interrupted()) return;
        interruptedRequest = request;
        interruptedEpoch = epoch;
        suspend();
    }

    // A host-initiated replacement may have arrived before the UDP channel
    // recovered. Keep its first rendered frame for the normal handshake.
    boolean finishInterruption() {
        boolean replaced = target && request == interruptedRequest && epoch > interruptedEpoch && !needsResume;
        interruptedRequest = interruptedEpoch = 0;
        return replaced;
    }

    int select(int token) {
        if (find(token) == null || request == Integer.MAX_VALUE) throw new IllegalArgumentException();
        suspend();
        interruptedRequest = interruptedEpoch = 0;
        desired = token;
        return ++request;
    }

    boolean target(int id,int token,int generation,boolean control,boolean gestures) {
        if (id != request || desired == 0 || token != desired || generation <= epoch) return false;
        suspend();
        epoch = generation;
        live = control;
        swipe = gestures;
        target = true;
        return true;
    }

    // An authenticated target and the corresponding decoder may arrive in either order.
    void rendered(int generation,int number) {
        if (generation <= 0 || number <= 0 || generation < renderedEpoch) return;
        renderedEpoch = generation;
        renderedFrame = number;
    }

    // An earlier frame receipt may have unlocked the host even if its
    // control reply has not arrived yet. Keep the request for a fresh epoch
    // across intermediate "hidden" statuses. Only a new target can clear it.
    boolean surfaceReset() {
        if (sent != 0) needsResume = true;
        renderedEpoch = renderedFrame = 0;
        sent = 0;
        ready = inputPaused = held = false;
        verify = requested = checking = awaitingResult = false;
        blur();
        return needsResume;
    }

    int frameToConfirm() {
        if (!target || interrupted() || needsResume || sent != 0 || renderedEpoch != epoch || renderedFrame == 0) return 0;
        sent = renderedFrame;
        return sent;
    }

    boolean confirm(int id,int generation,boolean control,boolean gestures) {
        return confirm(id,generation,control,gestures,false,false);
    }

    boolean confirm(int id,int generation,boolean control,boolean gestures,boolean allowVerify,boolean trial) {
        if (!target || interrupted() || id != request || generation != epoch || sent == 0 || renderedEpoch != epoch
                || control != live) return false;
        ready = true;
        swipe = gestures;
        visible = desired;
        if (!held) verification(allowVerify,trial);
        return true;
    }

    // Only an accepted control update can announce a trial or grant a swipe.
    private void verification(boolean allow,boolean trial) {
        verify = live && allow && screens.length > 1;
        requested = false;
        checking = live && trial;
        awaitingResult = checking && (awaitingResult || !swipe);
    }

    boolean requestVerification(int id,int token,int generation) {
        if (!canVerify() || id != request || token != desired || token != visible || generation != epoch) return false;
        requested = true;
        return true;
    }

    void verificationDeclined() { requested = false; }
    void trialReleased() { if (active() && checking) awaitingResult = true; }

    void tapped(int stroke) {
        blur();
        if (active() && stroke > 0) tap = stroke;
    }

    boolean grant(int generation,int stroke,int id) {
        if (!active() || generation != epoch || stroke <= 0 || stroke != tap || focus != 0 || id <= 0)
            return false;
        focus = id;
        return true;
    }

    enum Revocation { STALE, CLEARED, UNCONFIRMED }

    Revocation revoked(int generation,int stroke,int id) {
        if (generation != epoch || stroke == 0 || stroke != tap || id != focus) return Revocation.STALE;
        // Host sends blur before its negative edit receipts. Retain the
        // uncertainty as an outcome, never the invalidated edit or focus.
        boolean pending = outstanding() > 0;
        blur();
        return pending ? Revocation.UNCONFIRMED : Revocation.CLEARED;
    }

    void blur() { tap = focus = nextEdit = lastEdit = 0; }

    boolean matches(int generation,int id) {
        return active() && generation == epoch && focus > 0 && id == focus;
    }

    int allocateEdit(int id) {
        if (!matches(epoch,id) || outstanding() >= 8 || nextEdit == Integer.MAX_VALUE) return 0;
        return ++nextEdit;
    }

    boolean edited(int generation,int id,int seq,boolean ok) {
        if (!matches(generation,id) || seq <= lastEdit) return false;
        if (!ok || seq > nextEdit || seq != lastEdit+1) blur();
        else lastEdit = seq;
        return true;
    }

    /** Bind an exact codec media timestamp to an already decoded access unit. */
    static final class Frames {
        private final long[] times = new long[32];
        private final int[] numbers = new int[32];
        private int cursor;
        private boolean seen;
        synchronized void add(long time,int frame) {
            if (seen) return;
            times[cursor] = time;
            numbers[cursor] = frame;
            cursor = (cursor+1) % times.length;
        }
        synchronized int rendered(long time) {
            if (seen || time <= 0) return 0;
            for (int i=0; i<times.length; ++i) if (time == times[i]) {
                seen = true;
                return numbers[i];
            }
            return 0;
        }
    }
}
