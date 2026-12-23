package dev.leo.touchlab;

import java.util.ArrayDeque;
import java.util.LinkedHashSet;
import java.util.Locale;
import java.util.Set;

/**
 * One attempt lasts from the first down to the last up. No click, scroll or OS
 * key is sent. An upgrade to three contacts never replays lower-order gestures.
 * Time is MotionEvent uptime in ms; all coordinates are already in dp.
 */
final class GestureEngine {
    static final int SWIPE_FINGERS = 3;
    enum Axis { NONE, HORIZONTAL, VERTICAL }
    enum Phase { READY, TRACKING, ENDED, RETRACTED, CANCELLED, INCOMPLETE }
    enum Action { DOWN, ADD, MOVE, REMOVE, UP, CANCEL, LOST }
    private static final int MAX_EVENTS = 20;
    private final Set<Integer> contacts = new LinkedHashSet<>();
    private final ArrayDeque<String> history = new ArrayDeque<>();
    private final StringBuilder order = new StringBuilder();
    private Trace trace;
    private final boolean keepHistory;
    final FullscreenChecks checks = new FullscreenChecks();

    Axis axis = Axis.NONE;
    Phase phase = Phase.READY;
    int peak, attempts, threeSeen, complete, systemCancels, interruptions, retracts, sequential;
    int horizontal, up, down, holds;
    float progress, furthest;
    long started, elapsed;
    String details = "", lastTrace = "";
    int lastTraceNumber;
    boolean lifting, reversed, systemCancelled;
    private boolean splitLift, earlyLift, fullscreen;
    private float anchorX, anchorY, spanX, spanY, holdPoint;
    private int direction;
    private long threeStart, holdStart, longestHold, firstLift, lastTime;

    GestureEngine() { this(true); }
    GestureEngine(boolean keepHistory) { this.keepHistory = keepHistory; }

    int fingers() { return contacts.size(); }
    boolean active() { return phase == Phase.TRACKING; }
    String order() { return order.toString(); }
    String direction() {
        if (axis == Axis.HORIZONTAL) return direction < 0 ? "向左" : "向右";
        if (axis == Axis.VERTICAL) return direction < 0 ? "向上" : "向下";
        return "待定";
    }
    long hold(long now) {
        if (!active() || lifting || holdStart < 0) return longestHold;
        return Math.max(longestHold, now - holdStart);
    }
    String status() {
        if (phase == Phase.READY) return "等待三指落下";
        if (!active()) return details;
        if (lifting) return "分批抬手中";
        if (peak < SWIPE_FINGERS) return "等待其余手指";
        if (axis == Axis.NONE) return "已收到三指，请滑动";
        return direction() + (reversed ? " · 已回拉" : " · 方向已锁定");
    }

    private void begin(long now, float width, float height) {
        phase = Phase.TRACKING;
        axis = Axis.NONE;
        started = lastTime = now;
        elapsed = longestHold = 0;
        holdStart = -1;
        contacts.clear();
        order.setLength(0);
        lifting = reversed = splitLift = earlyLift = systemCancelled = false;
        peak = direction = 0;
        progress = furthest = 0;
        trace = null;
        details = "";
        // Limit physical travel on large tablets. Full travel is one desktop.
        spanX = Math.max(72, Math.min(280, width * .42f));
        spanY = Math.max(72, Math.min(220, height * .42f));
    }

    // A lift frame still includes the departing pointer. Center is calculated
    // from the complete frame, never from the remaining subset.
    void event(Action action, long now, int id, int count, float cx, float cy, float width, float height) {
        event(action, now, id, count, cx, cy, width, height, false);
    }

    void event(Action action, long now, int id, int count, float cx, float cy, float width, float height,
               boolean inFullscreen) {
        if (action == Action.DOWN) {
            if (active()) interrupt(now, "上一轮未收到抬手");
            begin(now, width, height);
            fullscreen = inFullscreen;
        }
        if (!active()) return;
        now = Math.max(lastTime, now);
        lastTime = now;
        if (action == Action.LOST || action == Action.CANCEL) {
            systemCancels++;
            systemCancelled = true;
            stamp(action == Action.LOST ? "指取消#" + id : "CANCEL", now);
            finish(Phase.CANCELLED, action == Action.LOST ? "单指被系统取消" : "系统取消了手势", now);
            return;
        }
        boolean add = action == Action.DOWN || action == Action.ADD;
        if (add) {
            if (!contacts.add(id)) {
                interrupt(now, "触点编号重复");
                return;
            }
            stamp("+" + id, now);
            peak = Math.max(peak, count);
        }
        if (count != contacts.size() || count < 1) {
            interrupt(now, "触点流不完整");
            return;
        }
        if (count > SWIPE_FINGERS || ((lifting || earlyLift) && add)) {
            interrupt(now, count > SWIPE_FINGERS ? "多于三指" : "抬手后又有新触点");
            return;
        }
        if (count == SWIPE_FINGERS && !lifting) {
            if (add) {
                threeSeen++;
                threeStart = now;
                anchorX = cx;
                anchorY = cy;
            } else {
                sample(now, cx - anchorX, cy - anchorY);
            }
        }
        if (action != Action.UP && action != Action.REMOVE) return;
        if (!contacts.remove(id) || (action == Action.UP) != contacts.isEmpty()) {
            interrupt(now, "缺少触点记录");
            return;
        }
        stamp("−" + id, now);
        if (peak < SWIPE_FINGERS) earlyLift = true;
        if (peak == SWIPE_FINGERS && !lifting) {
            firstLift = now;
            lifting = true;
        }
        if (!contacts.isEmpty()) return;
        if (peak < SWIPE_FINGERS || axis == Axis.NONE) {
            finish(Phase.INCOMPLETE, peak < SWIPE_FINGERS ? "仅收到 " + peak + " 指" : "三指已到达 · 方向未确定", now);
            return;
        }
        splitLift = now - firstLift >= 80;
        complete++;
        if (splitLift) sequential++;
        if (axis == Axis.HORIZONTAL) {
            horizontal++;
            if (longestHold >= 1000) holds++;
        } else if (direction < 0) up++;
        else down++;
        if (Math.abs(progress) >= .5f) {
            finish(Phase.ENDED, direction() + " · 完整结束", now);
        } else {
            retracts++;
            finish(Phase.RETRACTED, direction() + (reversed ? " · 回拉取消" : " · 未过半，取消"), now);
        }
    }

    private void sample(long now, float x, float y) {
        if (axis == Axis.NONE) {
            float dx = Math.abs(x), dy = Math.abs(y);
            if (Math.max(dx, dy) < 12 || Math.max(dx, dy) < Math.min(dx, dy) * 1.25f) return;
            axis = dx > dy ? Axis.HORIZONTAL : Axis.VERTICAL;
            direction = (axis == Axis.HORIZONTAL ? x : y) < 0 ? -1 : 1;
            if (keepHistory && axis == Axis.HORIZONTAL) trace = new Trace(threeStart);
            stamp(direction(), now);
        }
        float raw = axis == Axis.HORIZONTAL ? x / spanX : y / spanY;
        // A pull past the starting point cancels instead of selecting a second space.
        progress = direction * Math.max(0, Math.min(1, direction * raw));
        float distance = Math.abs(progress);
        furthest = Math.max(furthest, distance);
        if (furthest - distance >= .08f) reversed = true;
        if (holdStart >= 0) longestHold = Math.max(longestHold, now - holdStart);
        if (distance < .30f || distance > .70f) holdStart = -1;
        else if (holdStart < 0 || Math.abs(holdPoint - progress) > .03f) {
            holdStart = now;
            holdPoint = progress;
        }
        if (trace != null) trace.update(now, progress);
    }

    void interrupt(long now, String reason) {
        if (!active()) return;
        interruptions++;
        finish(Phase.CANCELLED, reason, Math.max(lastTime, now));
    }

    private void finish(Phase next, String reason, long now) {
        phase = next;
        attempts++;
        elapsed = now - started;
        details = reason;
        if (!keepHistory) {
            contacts.clear();
            return;
        }
        if (trace != null) {
            lastTraceNumber = attempts;
            lastTrace = trace.finish(lifting ? firstLift : now, progress, next == Phase.ENDED);
            if (lastTrace.isEmpty()) details += " · 轨迹过长";
        }
        if (fullscreen) checks.record(this, longestHold, splitLift);
        if (history.size() >= MAX_EVENTS) history.removeFirst();
        history.addLast("#" + attempts + (fullscreen ? "  全屏  " : "  普通  ") + details + "  " + elapsed + " ms  "
                + "峰值 " + peak + " 指  " + (int)(progress * 100) + "%  "
                + "半程停留 " + longestHold + " ms" + (splitLift ? "  分批抬手" : "")
                + "\n  " + order);
        contacts.clear();
        trace = null;
    }
    private void stamp(String action, long now) {
        if (keepHistory && order.length() < 500) order.append(action).append('@').append(now - started).append("  ");
    }
    String report() {
        StringBuilder s = new StringBuilder("手势共 " + attempts + " 轮，收到三指 " + threeSeen
                + "，方向明确并完整抬手 " + complete + "（含主动取消 " + retracts + "），系统取消 "
                + systemCancels + "，其他中断 " + interruptions + "。\n横向 " + horizontal
                + "，上滑 " + up + "，下滑 " + down + "，横向半程停留至少一秒 " + holds
                + "，三指分批抬手 " + sequential + "。\n最近 20 轮，+ 落指，− 抬指，编号 @ 相对毫秒。\n");
        for (String item : history) s.append(item).append('\n');
        return checks.report() + "\n" + s;
    }

    static final class Trace {
        private final long origin;
        private final StringBuilder rows = new StringBuilder("0\tbegin\t0.00000\n");
        private long last, pending = -1;
        private float value, pendingValue;
        private boolean tooLong;
        Trace(long origin) { this.origin = origin; }
        private void row(long at, String phase, float amount) {
            // Bound memory even if a contact remains down indefinitely.
            if (at > 30000 || rows.length() > 140000) {
                tooLong = true;
                return;
            }
            last = at;
            value = amount;
            rows.append(at).append('\t').append(phase).append('\t')
                    .append(String.format(Locale.ROOT, "%.5f", amount == 0 ? 0f : amount)).append('\n');
        }
        private void flushPending() {
            if (pending < 0) return;
            if (pending - last > 80) row(pending - 1, "update", value);
            row(pending, "update", pendingValue);
            pending = -1;
        }
        void update(long now, float amount) {
            if (tooLong || now - origin > 30000) { tooLong = true; return; }
            // Keep the newest sample in each 8 ms interval. An upcoming hold
            // or lift must preserve even a very short final movement.
            long t = Math.min(29999, Math.max(1, now - origin));
            if (pending >= 0 && t > pending &&
                    (last == 0 || pending - last >= 8 || t - pending > 80)) flushPending();
            pending = t;
            pendingValue = amount;
        }
        String finish(long now, float amount, boolean ok) {
            flushPending();
            long t = Math.max(last + 1, now - origin);
            if (t - last > 80) row(t - 1, "update", value);
            row(t, ok ? "end" : "cancel", amount);
            return tooLong ? "" : rows.toString();
        }
    }
}
