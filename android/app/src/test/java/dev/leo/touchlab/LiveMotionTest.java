package dev.leo.touchlab;

import java.util.ArrayList;
import dev.leo.touchlab.LiveMotion.Outcome;
import static dev.leo.touchlab.GestureEngine.Action.*;

/** Real three-finger recognition with a recording sink. No device or network required. */
public final class LiveMotionTest {
    private final ArrayList<Integer> phases = new ArrayList<>();
    private final ArrayList<Integer> axes = new ArrayList<>();
    private final ArrayList<Float> values = new ArrayList<>();
    private final LiveMotion live = new LiveMotion((phase,axis,progress) -> {
        phases.add(phase); axes.add(axis); values.add(progress);
    });
    private long now;
    private void event(GestureEngine.Action a,int id,int n,float x,float y) {
        now += 5;
        live.event(a,now,now,id,n,500+x,300+y,1000,640);
    }
    private void start() {
        event(DOWN,1,1,0,0);
        for (int i=2;i<=3;i++) event(ADD,i,i,0,0);
    }
    private void move(float x,float y) { event(MOVE,0,3,x,y); }
    private void release(float x,float y) {
        event(REMOVE,3,3,x,y);
        int sent = phases.size();
        event(MOVE,0,2,-400,-150);
        now+=400;
        event(REMOVE,2,2,350,200);
        assert phases.size()==sent : "lift changed frozen position";
        event(UP,1,1,230,-200);
    }
    private void check(int axis, int terminal, float... updates) {
        int last = phases.size()-1;
        assert last==updates.length+1 : phases;
        assert phases.get(0)==LiveClient.BEGIN && values.get(0)==0;
        for (int i=0;i<=last;i++) assert axes.get(i)==axis;
        for (int i=0;i<updates.length;i++) {
            assert phases.get(i+1)==LiveClient.UPDATE;
            assert values.get(i+1)==updates[i] : values;
        }
        assert phases.get(last)==terminal && values.get(last)==updates[updates.length-1] : values;
        phases.clear(); axes.clear(); values.clear();
    }
    private void desktop() {
        event(DOWN,1,1,0,0);
        event(ADD,2,2,0,0);
        event(ADD,3,3,0,0);
        event(CANCEL,3,3,40,0);
        start(); move(6,-4); move(60,58);
        assert phases.isEmpty();
        move(-140,0);
        now+=1400;
        move(-140,250);
        assert live.engine.hold(now)>=1400;
        assert phases.size()==2;
        move(-210,80);
        move(70,130);
        release(70,130);
        check(LiveClient.HORIZONTAL,LiveClient.CANCEL,-.5f,-.75f,0);
        start(); move(390,10); release(140,0);
        check(LiveClient.HORIZONTAL,LiveClient.END,1,.5f);
        start(); release(-350,10);
        check(LiveClient.HORIZONTAL,LiveClient.END,-1);
        start(); move(70,0); release(70,0);
        check(LiveClient.HORIZONTAL,LiveClient.CANCEL,.25f);
        assert live.begun==4 && live.completed==2 && live.cancelled==2;
        assert live.engine.lastTrace.isEmpty() && live.engine.order().isEmpty();
    }
    private void windows() {
        start(); move(5,-165); release(180,-165);
        check(LiveClient.VERTICAL,LiveClient.END,-.75f);
        start(); move(5,165); release(180,165);
        check(LiveClient.VERTICAL,LiveClient.END,.75f);
        start(); move(3,220); release(0,55);
        check(LiveClient.VERTICAL,LiveClient.CANCEL,1,.25f);
    }
    private void progressSamples() {
        start(); move(5,0); // Below the threshold, no locked axis yet.
        move(390,0); move(400,0); move(450,0);
        move(140,0); move(140,20);
        move(-70,0); move(-90,0); release(70,0);
        check(LiveClient.HORIZONTAL,LiveClient.CANCEL,1,.5f,0,.25f);
        assert live.report().contains("三指采样 · 进度变化 4 次，边界未变 3 次，区间未变 1 次。");
        start(); move(-300,0); release(-350,0);
        check(LiveClient.HORIZONTAL,LiveClient.END,-1);
        assert live.report().contains("三指采样 · 进度变化 5 次，边界未变 4 次，区间未变 1 次。");
    }
    private void contactBoundaries() {
        // Large two-finger motion must not start either desktop gesture.
        for (int x : new int[]{0,280}) {
            event(DOWN,1,1,0,0);
            event(ADD,2,2,0,0);
            event(MOVE,0,2,x,x==0 ? -220 : 0);
            event(REMOVE,2,2,x,x==0 ? -220 : 0);
            event(UP,1,1,0,0);
        }
        assert phases.isEmpty() && live.begun==0 && live.engine.threeSeen==0;

        // The third contact resets the centroid after a moving two-finger start.
        event(DOWN,1,1,0,0);
        event(ADD,2,2,0,0);
        event(MOVE,0,2,-300,0);
        event(ADD,3,3,-120,0);
        event(MOVE,0,3,-120,0);
        assert phases.isEmpty();
        move(90,0);
        release(90,0);
        check(LiveClient.HORIZONTAL,LiveClient.END,.75f);

        for (boolean locked : new boolean[]{false,true}) {
            start();
            if (locked) move(0,-165);
            event(ADD,4,4,0,-220);
            event(REMOVE,4,4,0,-220);
            move(-280,0);
            event(CANCEL,0,3,0,0);
            release(-280,0);
            if (locked) check(LiveClient.VERTICAL,LiveClient.CANCEL,-.75f);
            else assert phases.isEmpty() : "fourth finger cannot start a swipe";
        }
        assert live.begun==2 && live.completed==1 && live.cancelled==1;
        start(); move(210,0); release(210,0);
        check(LiveClient.HORIZONTAL,LiveClient.END,.75f);
    }
    private void interrupted() {
        for (GestureEngine.Action reason : new GestureEngine.Action[]{CANCEL,LOST,ADD}) {
            start(); move(210,0);
            event(reason,reason==ADD?4:3,reason==ADD?4:3,0,0);
            release(210,0);
            check(LiveClient.HORIZONTAL,LiveClient.CANCEL,.75f);
        }
        start(); move(-140,0); event(REMOVE,3,3,-140,0); event(ADD,5,3,150,0);
        check(LiveClient.HORIZONTAL,LiveClient.CANCEL,-.5f);
        start(); move(140,0); start();
        check(LiveClient.HORIZONTAL,LiveClient.CANCEL,.5f);
        move(0,-220); live.interrupt(now,"模式改变"); release(0,-220);
        check(LiveClient.VERTICAL,LiveClient.CANCEL,-1);
        start(); move(-140,0); now += LiveMotion.LIMIT_MS;
        assert live.expired(now);
        release(-280,0);
        check(LiveClient.HORIZONTAL,LiveClient.CANCEL,-.5f);
        start(); move(210,0);
        event(REMOVE,3,3,210,0); event(REMOVE,2,2,210,0);
        live.event(UP,now,now+301,1,1,710,300,1000,640);
        check(LiveClient.HORIZONTAL,LiveClient.CANCEL,.75f);
        now += 305;
        start(); move(210,0); live.close(now,"离开页面");
        release(210,0); start(); move(-280,0); release(-280,0);
        check(LiveClient.HORIZONTAL,LiveClient.CANCEL,.75f);
        assert live.completed==0 && live.cancelled==live.begun;
    }
    private void recoveryNotice() {
        LiveMotion.Contact contact=live.contact;
        contact.interrupt();
        assert contact.message(true,false,Outcome.NONE).equals("正在确认连接");
        assert !contact.message(true,true,Outcome.NONE).contains("抬手");

        // A reset ends the recognizer but leaves the original physical stroke.
        contact.down();
        start(); move(210,0);
        contact.interrupt();
        live.interrupt(++now,"等待新手势");
        assert !live.engine.active() && contact.needsLift();
        assert contact.message(true,false,Outcome.NONE).equals("正在确认连接，请先抬手");
        assert contact.message(true,true,Outcome.NONE).contains("请先抬手");
        move(-210,0);
        event(REMOVE,3,3,0,0);
        event(REMOVE,2,2,0,0);
        assert contact.message(false,false,Outcome.NONE).contains("请先抬手");
        contact.release();
        event(UP,1,1,0,0);
        check(LiveClient.HORIZONTAL,LiveClient.CANCEL,.75f);
        assert contact.message(false,false,Outcome.NONE).equals("连接已恢复");

        // A previously submitted END may have been applied even if its ACK
        // never arrived. Rechecking and recovering don't settle the outcome.
        contact.down();
        start(); move(210,0); contact.release(); release(210,0);
        check(LiveClient.HORIZONTAL,LiveClient.END,.75f);
        contact.interrupt();
        assert contact.message(true,false,Outcome.UNKNOWN).equals("正在确认连接，操作结果未确认");
        assert Outcome.UNKNOWN.recovered(0)==Outcome.UNKNOWN;
        assert contact.message(false,false,Outcome.UNKNOWN).equals("连接已恢复，操作结果未确认");
        assert Outcome.UNKNOWN.recovered(LiveClient.RESOLVED_END)==Outcome.COMPLETED;
        assert Outcome.UNKNOWN.recovered(LiveClient.SEALED_END)==Outcome.ABORTED;
        for (Outcome result : Outcome.values()) {
            contact.down(); contact.interrupt();
            assert contact.message(false,false,result).contains("请先抬手");
            assert !contact.message(true,true,result).contains("已恢复");
            contact.release();
            String message=contact.message(false,false,result);
            assert !message.contains("抬手") && message.contains(result.text);
        }

        // An input blocked before recognition, followed by CANCEL/focus loss.
        contact.down(); contact.interrupt();
        assert !live.engine.active() && contact.needsLift();
        contact.release();
        assert !contact.message(true,false,Outcome.NONE).contains("抬手");
        contact.down();
        assert contact.held() && !contact.needsLift();
        start(); move(-210,0); contact.release(); release(-210,0);
        check(LiveClient.HORIZONTAL,LiveClient.END,-.75f);
    }
    private void rotate() {
        start(); move(-200,0);
        live.interrupt(++now,"屏幕布局改变");
        live.interrupt(++now,"屏幕尺寸改变");
        // Delayed pre-rotation events cannot finish a cancelled stroke.
        release(-200,0);
        check(LiveClient.HORIZONTAL,LiveClient.CANCEL,-200f/280);
        // Keep the same paired recognizer. The next DOWN measures the
        // portrait width rather than reusing the old horizontal travel.
        for (int i=1;i<=3;i++) {
            now+=5;
            live.event(i==1 ? DOWN : ADD,now,now,i,i,230,400,500,1000);
        }
        now+=5;
        live.event(MOVE,now,now,0,3,335,400,500,1000);
        for (int i=3;i>=1;i--) {
            now+=5;
            live.event(i==1 ? UP : REMOVE,now,now,i,i,335,400,500,1000);
        }
        check(LiveClient.HORIZONTAL,LiveClient.END,.5f);
    }
    private void replies() {
        assert live.report().contains("实测 · 尚无进度回执");
        for (int i=1;i<=20;i++) live.reply(false,LiveClient.ACTIVE_ACK,i);
        live.reply(false,"Mac 预演",101);
        live.reply(false,LiveClient.COMPLETED,78);
        live.reply(true,LiveClient.ACTIVE_ACK,3);
        live.reply(true,LiveClient.ACTIVE_ACK,-1);
        live.reply(true,LiveClient.ABORTED,100);
        live.close(now,"离开");
        live.reply(true,LiveClient.ACTIVE_ACK,320);
        String report = live.report();
        assert report.contains("预演 · 进度回执 20 次，往返中位数 10 ms，P95 19 ms，最长 20 ms") : report;
        assert report.contains("实测 · 进度回执 1 次，往返中位数 3 ms") : report;
        assert report.contains("Mac 回复完成 1 次") && report.contains("中止 1 次") : report;
    }
    public static void main(String[] args) {
        new LiveMotionTest().desktop();
        new LiveMotionTest().windows();
        new LiveMotionTest().progressSamples();
        new LiveMotionTest().contactBoundaries();
        new LiveMotionTest().interrupted();
        new LiveMotionTest().recoveryNotice();
        new LiveMotionTest().rotate();
        new LiveMotionTest().replies();
        System.out.println("PASS   实时三指锁轴、半程停留回拉、首抬冻结、末抬提交、丢指、第四指中断、超时与断开");
    }
}
