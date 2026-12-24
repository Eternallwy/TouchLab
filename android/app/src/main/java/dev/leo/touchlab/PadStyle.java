package dev.leo.touchlab;

import android.content.res.ColorStateList;
import android.graphics.Color;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.view.Gravity;
import android.view.View;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.TextView;

/** Shared palette, hit sizes and layout primitives for the Pad. */
final class PadStyle {
    static final int BG = 0xff0e1013, LAYER = 0xff1a1d22, LINE = 0xff363c45;
    static final int INK = 0xffe8eaed, MUTED = 0xffadb5c1, GREEN = 0xff2ec4b6, ACCENT = 0xff64dbce;
    static final int ALERT = 0xffff8988, AMBER = 0xfff2a93b;
    static final int FILL = -1, AUTO = -2;
    final MainActivity host;
    PadStyle(MainActivity host) { this.host = host; }
    int dp(int n) { return host.dp(n); }

    GradientDrawable box(int color,int border,int radius) {
        GradientDrawable bg = host.panel(color,radius);
        if (border != 0) bg.setStroke(Math.max(1,dp(1)),border);
        return bg;
    }

    LinearLayout stack(boolean row) {
        LinearLayout layout = host.stack(row);
        layout.setGravity(Gravity.CENTER);
        return layout;
    }

    TextView label(String text,int size,int color,boolean bold) {
        TextView view = host.label(text,size,color,bold);
        view.setGravity(Gravity.CENTER);
        return view;
    }

    Drawable icon(int resource,int size,int color) {
        Drawable image = host.getDrawable(resource).mutate();
        if (color != 0) image.setTint(color);
        image.setBounds(0,0,dp(size),dp(size));
        return image;
    }

    ImageView symbol(int resource,int color,int size) {
        ImageView image = new ImageView(host);
        image.setImageDrawable(icon(resource,size,color));
        image.setMinimumWidth(dp(size));
        image.setMinimumHeight(dp(size));
        return image;
    }

    void leading(TextView label,int icon,int size,int color) {
        label.setCompoundDrawablesRelative(icon(icon,size,color),null,null,null);
        label.setCompoundDrawablePadding(dp(8));
    }

    TextView action(String label,int icon,int color,Runnable task) {
        TextView button = label(label,15,color,false);
        button.setSingleLine(true);
        button.setMinWidth(dp(48));
        button.setMinHeight(dp(48));
        button.setPadding(dp(13),0,dp(13),0);
        if (icon != 0) leading(button,icon,22,color);
        button.setBackground(new RippleDrawable(ColorStateList.valueOf(0x305bb6ac),
                host.panel(Color.TRANSPARENT,10),null));
        if (task == null) {
            button.setClickable(true);
            button.setEnabled(false);
        } else {
            button.setFocusable(true);
            button.setOnClickListener(v -> task.run());
        }
        return button;
    }

    TextView primary(String name,int icon,Runnable task) {
        TextView button = action(name,icon,BG,task);
        button.setBackground(new RippleDrawable(ColorStateList.valueOf(0x40ffffff),host.panel(GREEN,12),null));
        button.setTextSize(16);
        button.setTypeface(android.graphics.Typeface.DEFAULT_BOLD);
        button.setPadding(dp(26),0,dp(26),0);
        button.setMinHeight(dp(54));
        return button;
    }

    ProgressBar ring(int color) {
        ProgressBar progress = new ProgressBar(host);
        progress.setIndeterminateTintList(ColorStateList.valueOf(color));
        return progress;
    }

    void place(LinearLayout parent,View child,int w,int h,int top) {
        host.place(parent,child,w > 0 ? dp(w) : w,h > 0 ? dp(h) : h,0,top);
    }

    void fill(LinearLayout parent,View child) { host.place(parent,child,0,AUTO,1,0); }

    void add(FrameLayout parent,View child,int w,int h,int gravity,int x,int y) {
        FrameLayout.LayoutParams lp = new FrameLayout.LayoutParams(
                w > 0 ? dp(w) : w,h > 0 ? dp(h) : h,gravity);
        if ((gravity & Gravity.HORIZONTAL_GRAVITY_MASK) == Gravity.RIGHT) lp.rightMargin = dp(x);
        else lp.leftMargin = dp(x);
        if ((gravity & Gravity.VERTICAL_GRAVITY_MASK) == Gravity.BOTTOM) lp.bottomMargin = dp(y);
        else lp.topMargin = dp(y);
        parent.addView(child,lp);
    }

    TextView brand() {
        TextView brand = label("触界",20,INK,true);
        leading(brand,R.drawable.ic_brand,40,0);
        return brand;
    }

    void header(LinearLayout parent,String title,Runnable close) {
        LinearLayout row = stack(true);
        TextView label = label(title,21,INK,true);
        label.setGravity(Gravity.START|Gravity.CENTER_VERTICAL);
        fill(row,label);
        TextView exit = action("",R.drawable.ic_x,MUTED,close);
        exit.setContentDescription("关闭");
        row.addView(exit);
        place(parent,row,FILL,AUTO,0);
    }

    void line(LinearLayout parent) {
        View spacer = new View(host);
        spacer.setBackgroundColor(LINE);
        place(parent,spacer,FILL,1,8);
    }

    LinearLayout panel() {
        LinearLayout card = stack(false);
        card.setPadding(dp(26),dp(18),dp(26),dp(24));
        card.setBackground(box(LAYER,LINE,18));
        card.setElevation(dp(9));
        return card;
    }

    void detail(LinearLayout list,int icon,String title,String text) {
        LinearLayout row = stack(true);
        place(row,symbol(icon,ACCENT,26),26,26,0);
        LinearLayout description = stack(false);
        description.setPadding(dp(18),0,0,0);
        description.setGravity(Gravity.START);
        description.addView(label(title,16,INK,true));
        TextView note = label(text,14,MUTED,false);
        note.setGravity(Gravity.START);
        place(description,note,AUTO,AUTO,4);
        fill(row,description);
        place(list,row,FILL,AUTO,18);
    }
}
