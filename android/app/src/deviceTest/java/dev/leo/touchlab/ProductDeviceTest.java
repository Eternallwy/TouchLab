package dev.leo.touchlab;

import android.view.KeyEvent;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import org.json.JSONObject;

/** Local framework checks only. No QR code, network, real typing or external app. */
final class ProductDeviceTest {
    static void parser() throws Exception {
        Method parse = SessionStream.class.getDeclaredMethod("parse",byte[].class);
        parse.setAccessible(true);
        String screens = "{\"n\":1,\"t\":\"screens\",\"epoch\":1,\"live\":true,\"screens\":"
                +"[{\"token\":5,\"x\":-2560,\"y\":0,\"w\":2560,\"h\":1440,\"name\":\"外接屏\"}]}";
        JSONObject offer = (JSONObject)parse.invoke(null,screens.getBytes(StandardCharsets.UTF_8));
        JSONObject display = offer.getJSONArray("screens").getJSONObject(0);
        if (!(offer.get("n") instanceof Long) || !(offer.get("live") instanceof Boolean)
                || !(display.get("x") instanceof Long) || display.getLong("x") != -2560
                || !"外接屏".equals(display.getString("name"))) throw new IllegalStateException();
        for (String invalid : new String[]{"{\"n\":1,\"n\":2,\"t\":\"ping\"}",screens+"{}",screens+"x",
                "{\"n\":1.25,\"t\":\"ping\"}","{\"n\":\"1\",\"t\":\"ping\"}"}) {
            try {
                parse.invoke(null,invalid.getBytes(StandardCharsets.UTF_8));
                throw new IllegalStateException();
            } catch (InvocationTargetException expected) {}
        }
    }

    static boolean editor(MainActivity host,StringBuilder events) {
        StringBuilder output = new StringBuilder();
        RemoteEditor editor = new RemoteEditor(host,true,new ImeCommit.Sink() {
            @Override public void edit(String op,String text) { output.append(text == null ? op : text); }
            @Override public void dismiss() { output.append("dismiss"); }
            @Override public void invalid() { output.append("invalid"); }
        });
        try {
            editor.setShowSoftInputOnFocus(false);
            host.setContentView(editor);
            if (!editor.requestFocus() || !editor.hasWindowFocus()) return false;
            EditorInfo attrs = new EditorInfo();
            InputConnection ic = editor.onCreateInputConnection(attrs);
            if (ic == null || (attrs.imeOptions & EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING)==0) return false;
            if (!ic.setComposingText("beijin",1) || !ic.deleteSurroundingText(1,0)
                    || !"beiji".contentEquals(editor.getText()) || output.length()!=0) return false;
            events.append("PAD_LOCAL composition=ok\n");
            if (!ic.beginBatchEdit() || !ic.commitText("北京",1) || output.length()!=0) return false;
            ic.endBatchEdit();
            ic.finishComposingText();
            if (!"北京".contentEquals(output) || editor.length()!=0) return false;
            if (!ic.setComposingText("🚀",1) || !ic.finishComposingText()) return false;
            if (!ic.deleteSurroundingTextInCodePoints(1,0)
                    || !ic.sendKeyEvent(new KeyEvent(KeyEvent.ACTION_DOWN,KeyEvent.KEYCODE_ENTER))) return false;
            if (!"北京🚀backspacenewline".contentEquals(output)) return false;
            events.append("PAD_LOCAL commit=ok\n");
            InputConnection fresh = editor.onCreateInputConnection(new EditorInfo());
            if (fresh == null || ic.commitText("x",1) || !fresh.setComposingText("word",1)) return false;
            editor.revoke();
            if (fresh.finishComposingText() || fresh.commitText("x",1) || editor.length()!=0
                    || !"北京🚀backspacenewline".contentEquals(output)) return false;
            events.append("PAD_LOCAL revoked=ok\n");
            return extendedEditor(host,events);
        } catch (RuntimeException failure) {
            events.append("PAD_LOCAL failed=").append(failure.getClass().getSimpleName()).append('\n');
            return false;
        } finally { editor.revoke(); }
    }

    private static boolean extendedEditor(MainActivity host,StringBuilder events) {
        StringBuilder output = new StringBuilder();
        RemoteEditor editor = new RemoteEditor(host,false,true,new ImeCommit.Sink() {
            @Override public void edit(String op,String text) { output.append(text == null ? op : text); }
            @Override public void dismiss() { output.append("dismiss"); }
            @Override public void invalid() { output.append("invalid"); }
        });
        try {
            editor.setShowSoftInputOnFocus(false);
            host.setContentView(editor);
            if (!editor.requestFocus() || !editor.hasWindowFocus()) return false;
            InputConnection ic = editor.onCreateInputConnection(new EditorInfo());
            if (ic == null || !ic.commitText("北京",1) || !"北京".contentEquals(ic.getTextBeforeCursor(8,0)))
                return false;
            if (!ic.setComposingText("huany",1) || !ic.deleteSurroundingText(1,0)
                    || !"北京huan".contentEquals(editor.getText()) || !"北京".contentEquals(output)) return false;
            if (!ic.commitText("欢迎",1) || !ic.commitText("你",1) || !ic.finishComposingText()
                    || !"北京欢迎你".contentEquals(output) || !"北京欢迎你".contentEquals(editor.getText())) return false;
            if (!ic.deleteSurroundingText(1,0)
                    || !ic.sendKeyEvent(new KeyEvent(KeyEvent.ACTION_DOWN,KeyEvent.KEYCODE_DEL))
                    || !"北京欢迎你backspace".contentEquals(output) || !"北京欢迎".contentEquals(editor.getText()))
                return false;
            if (!ic.setComposingText("draft",1)) return false;
            editor.shortcut(ImeCommit.Shortcut.LOCATION);
            if (ic.finishComposingText() || ic.commitText("stale",1) || editor.length()!=0
                    || !"北京欢迎你backspacelocation".contentEquals(output)) return false;
            InputConnection fresh = editor.onCreateInputConnection(new EditorInfo());
            if (fresh == null || !fresh.commitText("新",1) || !"新".contentEquals(editor.getText())) return false;
            editor.revoke();
            if (editor.length()!=0 || fresh.commitText("stale",1)
                    || !"北京欢迎你backspacelocation新".contentEquals(output)) return false;
            events.append("PAD_LOCAL context=ok\n");
            return true;
        } finally { editor.revoke(); }
    }
}
