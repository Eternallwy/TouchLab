package dev.leo.touchlab;

import java.nio.charset.StandardCharsets;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/** Per-editor commit boundary. Composition and candidates never enter the transport. */
final class ImeCommit {
    // One entry per host-approved operation. Never send a free-form key code.
    enum Shortcut {
        LEFT("left","←","向左"), UP("up","↑","向上"), DOWN("down","↓","向下"), RIGHT("right","→","向右"),
        ESCAPE("escape","Esc","退出"), TAB("tab","Tab","制表键"),
        LOCATION("location","⌘L","定位地址栏"), SELECT_ALL("selectAll","⌘A","全选"),
        UNDO("undo","⌘Z","撤销"), REDO("redo","⇧⌘Z","重做"),
        COPY("copy","⌘C","复制"), PASTE("paste","⌘V","粘贴"), CUT("cut","⌘X","剪切");

        final String wire, label, description;
        Shortcut(String wire,String label,String description) {
            this.wire = wire;
            this.label = label;
            this.description = description;
        }
    }

    // The first request on any new editor may race input connection setup.
    // Visibility or dismissal permanently ends the retry for this editor.
    static final class ShowRetry {
        static final long DELAY_MS = 450;
        private final long started;
        private boolean pending = true;

        ShowRetry(long now) { started = now; }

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
        default boolean room(int count) { return count <= 8; }
    }
    private static final Pattern GRAPHEME = Pattern.compile("\\X");
    private static final int MAX_CONTEXT = 96, KEEP_CONTEXT = 48;
    private String context = "";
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
    void clearContext() { context = ""; depth = 0; forget(); }
    void revoke() { active = false; clearContext(); }

    static int lastCluster(CharSequence text) {
        Matcher clusters = GRAPHEME.matcher(text);
        int start = 0;
        while (clusters.find()) start = clusters.start();
        return start;
    }

    // The IME may revise a recently committed word. Compare only the bounded
    // suffix typed here, without ever reading the Mac's existing document.
    String update(String value,long now) {
        if (!available() || value.equals(context)) return context;
        int common = 0, removed = 0;
        Matcher old = GRAPHEME.matcher(context);
        while (old.find()) {
            if (removed == 0 && value.startsWith(old.group(),common)) common = old.end();
            else removed++;
        }
        String added = value.substring(common);
        boolean enter = "\n".equals(added) || "\r\n".equals(added);
        // Validate the replacement before sending even the first backspace.
        if ((!added.isEmpty() && !enter && !allowed(added,multiline))
                || !sink.room(removed + (added.isEmpty() ? 0 : 1))) {
            clearContext();
            sink.invalid();
            return "";
        }
        for (int i=0; i<removed && active; i++) backspace(now,false);
        if (!added.isEmpty()) commit(added,now);
        if (!active || enter) return context = "";
        int start = value.lastIndexOf('\n') + 1;
        if (value.length()-start > MAX_CONTEXT) {
            Matcher clusters = GRAPHEME.matcher(value);
            while (clusters.find() && value.length()-start > KEEP_CONTEXT) start = clusters.end();
        }
        return context = value.substring(start);
    }

    void shortcut(Shortcut key) {
        if (!active) return;
        clearContext();
        sink.edit("shortcut",key.wire);
    }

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
