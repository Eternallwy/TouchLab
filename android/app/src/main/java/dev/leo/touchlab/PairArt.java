package dev.leo.touchlab;

import android.content.Context;
import android.graphics.Canvas;
import android.graphics.DashPathEffect;
import android.graphics.Paint;
import android.graphics.Path;
import android.view.View;

/** Scalable line drawing used on the invitation and closed-session screens. */
final class PairArt extends View {
    private final boolean ended;
    private final Paint p = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Path path = new Path();
    private final DashPathEffect dash = new DashPathEffect(new float[]{3,5},0);

    PairArt(Context context,boolean ended) {
        super(context);
        this.ended = ended;
        p.setStrokeCap(Paint.Cap.ROUND);
        p.setStrokeJoin(Paint.Join.ROUND);
    }

    private void line(int color,float width) {
        p.setStyle(Paint.Style.STROKE);
        p.setColor(color);
        p.setStrokeWidth(width);
    }

    private void frame(Canvas c,float x,float y,float w,float h,float r,int fill,int edge) {
        p.setStyle(Paint.Style.FILL);
        p.setColor(fill);
        c.drawRoundRect(x,y,x+w,y+h,r,r,p);
        line(edge,1.5f);
        c.drawRoundRect(x,y,x+w,y+h,r,r,p);
    }

    private void scan(Canvas c,float x,float y,float w,float h) {
        line(PadStyle.ACCENT,2);
        for (int i=0; i<4; ++i) {
            float left = (i & 1) == 0 ? x : x+w, top = i < 2 ? y : y+h;
            c.drawLine(left,top,left+((i&1)==0 ? 8 : -8),top,p);
            c.drawLine(left,top,left,top+(i<2 ? 8 : -8),p);
        }
    }

    @Override protected void onDraw(Canvas c) {
        c.scale(getWidth()/348f,getHeight()/198f);
        line(0x45687987,1.5f);
        p.setPathEffect(dash);
        c.drawLines(new float[]{24,133,193,38,193,38,334,109,334,109,166,192,166,192,24,133,
                8,94,159,9,159,9,337,100},p);
        p.setPathEffect(null);
        c.save();
        c.translate(20,16);
        c.skew(0,.123f);
        frame(c,2,2,172,122,10,0xff1a2026,0xff809097);
        frame(c,6,0,172,122,10,0xff232b32,0xff809097);
        frame(c,12,7,160,106,5,0xff12181e,0xff53616b);
        c.drawLine(18,19,165,19,p);
        for (int i=19; i<32; i+=6) c.drawCircle(i,13,1,p);
        path.reset();
        path.moveTo(6,122); path.lineTo(-15,138); path.quadTo(-15,143,-7,143);
        path.lineTo(174,143); path.lineTo(178,122); path.close();
        p.setStyle(Paint.Style.FILL); p.setColor(0xff1a2026); c.drawPath(path,p);
        line(0xff809097,1.5f); c.drawPath(path,p);
        c.drawLines(new float[]{-15,138,173,138,56,124,50,132,50,132,99,132,99,132,99,124},p);
        if (!ended) {
            scan(c,73,47,33,36);
            c.drawLine(67,65,112,65,p);
        } else c.drawLine(74,65,111,65,p);
        c.restore();
        c.save();
        c.translate(191,78);
        c.skew(0,-.176f);
        frame(c,1,3,139,97,10,0xff28333b,0xff93a2ad);
        frame(c,0,0,139,97,10,0xff151b20,0xff93a2ad);
        frame(c,6,6,127,85,6,0xff1b252b,0xff45545e);
        c.drawLine(54,86,86,86,p);
        scan(c,46,23,44,32);
        p.setStyle(Paint.Style.FILL); p.setColor(PadStyle.GREEN); c.drawCircle(68,39,6,p);
        c.restore();
        line(ended ? 0xff82949b : PadStyle.GREEN,1.5f);
        path.reset(); path.moveTo(133,83); path.cubicTo(152,41,241,12,261,88);
        p.setPathEffect(dash); c.drawPath(path,p); p.setPathEffect(null);
        p.setStyle(Paint.Style.FILL); c.drawCircle(199,55,14,p);
        line(PadStyle.BG,2);
        c.drawLines(ended ? new float[]{194,50,204,60,204,50,194,60}
                : new float[]{192,55,197,59,197,59,206,51},p);
    }
}
