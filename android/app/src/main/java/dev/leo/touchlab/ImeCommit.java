package dev.leo.touchlab;

import java.nio.charset.StandardCharsets;

/** Per-editor commit boundary. Composition and candidates never enter the transport. */
final class ImeCommit {
    // One automatic request per new editor may race input connection setup.
    // Visibility or dismissal permanently ends the retry for this editor.
    static final class ShowRetry {
        static final long DELAY_MS = 450;
        private final long started;
        private boolean pending;

        ShowRetry(long now,boolean automatic) {
            started = now;
            pending = automatic;
        }

        void cancel() { pending = false; }

        boolean take(long now,boolean current) {
            long elapsed = now-started;
            boolean retry = pending && current && elapsed >= DELAY_MS && elapsed < 800;
            cancel();
            return retry;
        }
    }

    interface Sink {
        void edit(String operation, String text);
        void invalid();
        void dismiss();
    }
    private final boolean multiline;
    private final Sink sink;
    private boolean active = true;
    private int depth;
    private long lastCallback = -1;
    private int lastCodePoint = -1;

    ImeCommit(boolean multiline,Sink sink) { this.multiline = multiline; this.sink = sink; }

    void begin() { if (active) depth++; }
    void end() { if (depth > 0) depth--; }
    boolean available() { return active && depth == 0; }
    void forget() { lastCodePoint = -1; }
    void revoke() { active = false; depth = 0; lastCodePoint = -1; }

    static boolean allowed(String text, boolean multiline) {
        if (text == null || text.isEmpty() || text.length() > 4096) return false;
        int escaping = 0;
        for (int i=0; i<text.length();) {
            int cp = text.codePointAt(i);
            if (cp >= 0xd800 && cp <= 0xdfff || (Character.isISOControl(cp) && !(multiline && cp == '\n')))
                return false;
            if (!multiline && (cp == 0x2028 || cp == 0x2029)) return false;
            if (cp == '\n' || cp == '"' || cp == '\\' || cp == '/') escaping++;
            i += Character.charCount(cp);
        }
        int bytes = text.getBytes(StandardCharsets.UTF_8).length;
        return bytes <= 4096 && bytes + escaping <= 7900;
    }

    void commit(String text, long now) {
        if (!available() || text.isEmpty()) return;
        if ("\n".equals(text) || "\r\n".equals(text)) { enter(now,false); return; }
        if (!allowed(text,multiline)) { sink.invalid(); return; }
        // Remember the last single code point only within the same dispatch,
        // so that a duplicate software key event cannot type it a second time.
        lastCodePoint = text.codePointCount(0,text.length()) == 1 ? text.codePointAt(0) : -1;
        lastCallback = now;
        sink.edit("insert",text);
    }

    boolean suppress(int codePoint, long now) {
        boolean echo = codePoint == lastCodePoint && lastCallback >= 0
                && now >= lastCallback && now-lastCallback <= 40;
        lastCodePoint = -1;
        return echo;
    }

    void backspace(long now, boolean softKey) {
        if (!active || (softKey && suppress(8,now))) return;
        lastCodePoint = softKey ? -1 : 8;
        lastCallback = now;
        sink.edit("backspace",null);
    }

    void enter(long now,boolean softKey) {
        if (!active || (softKey && suppress(10,now))) return;
        lastCodePoint = softKey ? -1 : 10;
        lastCallback = now;
        if (multiline) sink.edit("newline",null);
        else sink.dismiss();
    }
}
