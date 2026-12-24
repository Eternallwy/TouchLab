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
    private int keyboard, nextKeyboard, lastScreenTap;
    private boolean keyboardSupported, manualKeyboard, keyboardAfterEdits;
    private int resumeFocus, resumeKeyboard;
    private long resumeBefore, pausedHeartbeat;
    private boolean hostHeld;
    private int renderedEpoch, renderedFrame, interruptedRequest, interruptedEpoch;
    private boolean target, ready, live, swipe, needsResume, inputPaused, held;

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
    int tap() { return tap; }
    int keyboard() { return keyboard; }
    boolean keyboardSupported() { return keyboardSupported; }
    boolean manualKeyboard() { return manualKeyboard; }
    int lastScreenTap() { return lastScreenTap; }
    boolean keyboardAfterEdits() { return keyboardAfterEdits; }
    void cancelKeyboardWait() { keyboardAfterEdits = false; }
    boolean hasSource() { return tap != 0 || keyboard != 0; }
    boolean currentSource(int lastTap) { return keyboard != 0 || (tap > 0 && tap == lastTap); }
    boolean focusExpired(long ageMillis) { return hasSource() && focus == 0 && ageMillis >= 1500; }
    int focus() { return focus; }
    int outstanding() { return nextEdit - lastEdit; }
    boolean room(int count) {
        return active() && focus > 0 && count > 0 && count <= 8-outstanding() && nextEdit <= Integer.MAX_VALUE-count;
    }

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
        keyboardSupported = manualKeyboard = false;
        sent = lastScreenTap = 0;
        blur();
    }

    // Missing a control echo invalidates the touch and editor, not the
    // authenticated picture. A new echo cannot revive either old input.
    void pauseInput() {
        if (!active()) return;
        inputPaused = true;
        if (!resumingKeyboard() || keyboard != 0) blur();
    }

    // Only an ordered host update for a confirmed control target can lift
    // this hold. A normal swipe permission update or UDP echo cannot.
    boolean hold(int id,int token,int generation,boolean control,boolean gestures,boolean next) {
        if (!ready || !live || !control || interrupted() || id != request || generation != epoch
                || token != desired || token != visible || held == next) return false;
        if (next) pauseInput();
        held = next;
        if (held && resumingKeyboard()) hostHeld = true;
        swipe = gestures;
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
        sent = lastScreenTap = 0;
        ready = inputPaused = held = keyboardSupported = manualKeyboard = false;
        blur();
        return needsResume;
    }

    int frameToConfirm() {
        if (!target || interrupted() || needsResume || sent != 0 || renderedEpoch != epoch || renderedFrame == 0) return 0;
        sent = renderedFrame;
        return sent;
    }

    boolean confirm(int id,int generation,boolean control,boolean gestures) {
        return confirm(id,generation,control,gestures,false);
    }

    boolean confirm(int id,int generation,boolean control,boolean gestures,boolean keyboardCapability) {
        return confirm(id,generation,control,gestures,keyboardCapability,false);
    }

    boolean confirm(int id,int generation,boolean control,boolean gestures,boolean keyboardCapability,boolean manual) {
        if (!target || interrupted() || id != request || generation != epoch || sent == 0 || renderedEpoch != epoch
                || control != live) return false;
        ready = true;
        swipe = gestures;
        keyboardSupported = control && keyboardCapability;
        manualKeyboard = keyboardSupported && manual;
        visible = desired;
        return true;
    }

    void tapped(int stroke) {
        blur();
        if (!active() || stroke <= 0) return;
        // The new host uses this only to order the keyboard request behind
        // a UDP click. It never grants an editor in response to the click.
        lastScreenTap = stroke;
        if (!manualKeyboard) tap = stroke;
    }

    boolean canRequestKeyboard() {
        return active() && keyboardSupported && focus == 0 && keyboard == 0 && nextKeyboard < Integer.MAX_VALUE;
    }

    // Closing the IME must not cancel an edit already in flight. Remember
    // only a new button press until the final receipt, never any input.
    boolean waitForEdits() {
        if (!active() || !manualKeyboard || focus == 0 || outstanding() == 0) return false;
        keyboardAfterEdits = true;
        return true;
    }

    // The old editor is already revoked. Keep only the identifiers needed
    // for the host to compare its original receiver against a fresh one.
    boolean rememberKeyboard(int sequence,int id,int pending,long time,long heartbeat) {
        if (!inputPaused || !manualKeyboard || !ready || visible != desired || sequence <= 0
                || id <= 0 || pending != 0 || resumingKeyboard()) return false;
        resumeKeyboard = sequence;
        resumeFocus = id;
        pausedHeartbeat = heartbeat;
        resumeBefore = time+1400;
        hostHeld = held;
        return true;
    }

    boolean resumingKeyboard() { return resumeFocus > 0; }
    int previousKeyboard() { return resumeKeyboard; }
    int previousFocus() { return resumeFocus; }
    boolean resumeExpired(long time) { return resumingKeyboard() && time >= resumeBefore; }
    boolean canResumeKeyboard(long time,long heartbeat) {
        return resumingKeyboard() && canRequestKeyboard() && manualKeyboard && !resumeExpired(time)
                && heartbeat-pausedHeartbeat >= 2;
    }

    boolean revokedBeforeHold(int generation,int sequence,int id) {
        return resumingKeyboard() && keyboard == 0 && generation == epoch && !hostHeld && sequence == resumeKeyboard
                && (id == 0 || id == resumeFocus);
    }

    private void forgetKeyboard() {
        resumeFocus = resumeKeyboard = 0;
        resumeBefore = pausedHeartbeat = 0;
        hostHeld = false;
    }

    // Manual requests share neither IDs nor timing with UDP taps. Never recycle
    // a request number within this session, even across a pause or a new screen.
    int requestKeyboard() {
        // Older hosts must resolve their automatic tap first.
        if (!canRequestKeyboard() || tap != 0) return 0;
        return keyboard = ++nextKeyboard;
    }

    boolean grant(int generation,int stroke,int id) {
        return grant(generation,stroke,0,id);
    }

    private boolean sourceMatches(int generation,int stroke,int sequence) {
        return active() && generation == epoch && hasSource() && stroke == tap && sequence == keyboard;
    }

    boolean grant(int generation,int stroke,int sequence,int id) {
        if (!sourceMatches(generation,stroke,sequence) || focus != 0 || id <= 0 || id == resumeFocus) return false;
        forgetKeyboard();
        focus = id;
        return true;
    }

    enum Revocation { STALE, CLEARED, DENIED, UNCONFIRMED }

    Revocation revoked(int generation,int stroke,int id) {
        return revoked(generation,stroke,0,id);
    }

    Revocation revoked(int generation,int stroke,int sequence,int id) {
        if (!sourceMatches(generation,stroke,sequence) || id != focus) return Revocation.STALE;
        // Host sends blur before its negative edit receipts. Retain the
        // uncertainty as an outcome, never the invalidated edit or focus.
        boolean pending = outstanding() > 0;
        boolean denied = keyboard != 0 && focus == 0;
        blur();
        if (denied) return Revocation.DENIED;
        return pending ? Revocation.UNCONFIRMED : Revocation.CLEARED;
    }

    void blur() {
        forgetKeyboard();
        keyboardAfterEdits = false;
        tap = keyboard = focus = nextEdit = lastEdit = 0;
    }

    boolean matches(int generation,int id) {
        return active() && generation == epoch && focus > 0 && id == focus;
    }

    int allocateEdit(int id) {
        if (!matches(epoch,id) || !room(1)) return 0;
        return ++nextEdit;
    }

    boolean edited(int generation,int id,int seq,boolean ok) {
        if (!matches(generation,id) || seq <= lastEdit) return false;
        if (!ok || seq > nextEdit || seq != lastEdit+1) blur();
        else lastEdit = seq;
        return true;
    }

    // Presentation only. The input gate closes immediately, even when
    // an idle pause ends before the user needs to see a warning.
    static final class PauseHint {
        private static final long IDLE_DELAY_MS = 750;
        private long deadline;
        private boolean shown;

        void begin(long now,boolean interrupted) {
            deadline = now + IDLE_DELAY_MS;
            shown = interrupted;
        }

        boolean reveal(long now,boolean attempted) {
            if (deadline == 0 || shown || (!attempted && now < deadline)) return false;
            shown = true;
            return true;
        }

        boolean visible() { return shown; }

        void clear() {
            deadline = 0;
            shown = false;
        }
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
