package dev.leo.touchlab;

import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.GeneralSecurityException;
import java.util.Arrays;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;
import javax.crypto.Cipher;
import javax.crypto.Mac;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;
import static dev.leo.touchlab.LiveWire.*;

/** Synthetic product approval and input, never connects to a desktop. */
public final class ProductTest {
    private static final String TEST_KEY = "00112233445566778899aabbccddeeff";

    private static void target() {
        ControlTarget state = new ControlTarget();
        ControlTarget.Screen a = new ControlTarget.Screen(1,"内建屏",3024,1964,0,0);
        ControlTarget.Screen b = new ControlTarget.Screen(2,"外接屏",2560,1440,-2560,0);
        assert state.offer(new ControlTarget.Screen[]{a,b},1,true);
        int first = state.select(1), second = state.select(2);
        assert !state.target(first,1,2,true,true);
        assert !state.target(second,1,2,true,true);
        assert state.target(second,2,3,true,false);
        assert !state.confirm(second,3,true,true);
        state.rendered(2,4);
        assert state.frameToConfirm() == 0;
        state.rendered(3,5);
        assert state.frameToConfirm() == 5;
        assert state.frameToConfirm() == 0;
        assert !state.confirm(second,3,false,false);
        assert state.confirm(second,3,true,false);
        assert state.active() && !state.swipe() && state.visible() == 2;
        state.tapped(10);
        state.tapped(11);
        assert !state.grant(3,10,92);
        assert !state.grant(2,11,93);
        assert state.grant(3,11,94);
        assert !state.grant(3,11,95);
        assert state.allocateEdit(94) == 1;
        assert state.allocateEdit(94) == 2;
        assert state.edited(3,94,1,true);
        assert !state.edited(3,94,1,true);
        assert state.edited(3,94,3,true) && state.focus() == 0;
        state.tapped(12);
        assert state.grant(3,12,96);
        for (int i=1; i<=8; i++) assert state.allocateEdit(96) == i;
        assert state.allocateEdit(96) == 0;
        int third = state.select(1);
        assert !state.active() && state.focus() == 0 && state.allocateEdit(96) == 0;
        assert !state.edited(3,96,2,true);
        state.rendered(4,8);
        assert state.target(third,1,4,true,true);
        assert state.frameToConfirm() == 8;
        assert state.surfaceReset(); // Frame sent, control reply still in flight.
        assert !state.confirm(third,4,true,true);
        state.rendered(4,9);
        assert state.frameToConfirm() == 0;
        state.suspend();
        assert !state.active() && !state.confirm(third,4,true,true);
        assert state.target(third,1,5,false,false);
        state.rendered(5,10);
        assert state.frameToConfirm() == 10;
        assert state.confirm(third,5,false,false) && state.ready() && !state.active();
        state.tapped(14);
        assert !state.grant(5,14,99);
        assert state.offer(new ControlTarget.Screen[]{b},6,true);
        assert !state.active() && !state.ready() && state.find(1) == null;
        ControlTarget.Frames frames = new ControlTarget.Frames();
        frames.add(3280,88);
        frames.add(3290,89);
        assert frames.rendered(3000) == 0 && frames.rendered(3290) == 89 && frames.rendered(3280) == 0;
    }

    private static void recovery() {
        ControlTarget state = new ControlTarget();
        ControlTarget.Screen a = new ControlTarget.Screen(1,"内建屏",3024,1964,0,0);
        assert state.offer(new ControlTarget.Screen[]{a},1,true);
        int request = state.select(1);
        assert state.target(request,1,2,true,true);
        assert !state.surfaceReset(); // Initial surface creation is not a recovery.
        state.rendered(2,17);
        assert state.frameToConfirm() == 17 && state.confirm(request,2,true,true);
        state.tapped(5);
        assert state.grant(2,5,7);
        assert state.allocateEdit(7) == 1;
        assert state.revoked(2,4,7) == ControlTarget.Revocation.STALE;
        assert state.revoked(1,5,7) == ControlTarget.Revocation.STALE;
        assert state.revoked(2,5,6) == ControlTarget.Revocation.STALE;
        assert state.outstanding() == 1;
        assert state.revoked(2,5,7) == ControlTarget.Revocation.UNCONFIRMED;
        assert state.revoked(2,5,7) == ControlTarget.Revocation.STALE;
        assert !state.edited(2,7,1,false) && state.focus() == 0;
        state.tapped(6);
        assert state.revoked(2,6,0) == ControlTarget.Revocation.CLEARED;
        state.tapped(7);
        assert state.grant(2,7,8) && state.allocateEdit(8) == 1;
        assert state.edited(2,8,1,true);
        assert state.revoked(2,7,8) == ControlTarget.Revocation.CLEARED;
        assert state.surfaceReset(); // Hidden while control UDP is still fresh.
        assert !state.active();
        assert state.surfaceReset(); // Same generation returns, send resume.
        state.rendered(2,18);
        assert state.frameToConfirm() == 0 && !state.confirm(request,2,true,true);
        state.suspend();
        assert !state.target(request,1,2,true,true);
        assert state.target(request,1,3,true,true);
        assert !state.surfaceReset();
        state.rendered(3,1);
        assert state.frameToConfirm() == 1 && state.confirm(request,3,true,true);
        assert state.surfaceReset();
        assert state.target(request,1,4,true,true); // Host already advanced, no extra resume.
        assert !state.surfaceReset();
        state.rendered(4,5);
        assert state.frameToConfirm() == 5 && state.confirm(request,4,true,true);
    }

    private static void inputPause() {
        ControlTarget state = new ControlTarget();
        ControlTarget.Screen a = new ControlTarget.Screen(1,"内建屏",3024,1964,0,0);
        ControlTarget.Screen b = new ControlTarget.Screen(2,"外接屏",2560,1440,-2560,0);
        assert state.offer(new ControlTarget.Screen[]{a,b},1,true);
        int id = state.select(1);
        assert state.target(id,1,2,true,true);
        state.rendered(2,1);
        assert state.frameToConfirm() == 1 && state.confirm(id,2,true,true);
        state.tapped(2);
        assert state.grant(2,2,3) && state.allocateEdit(3) == 1;
        state.pauseInput();
        assert state.inputPaused() && state.ready() && !state.active();
        assert state.visible() == 1 && state.epoch() == 2 && state.frameToConfirm() == 0;
        assert state.focus() == 0 && state.tap() == 0 && state.outstanding() == 0;
        assert !state.edited(2,3,1,true) && !state.grant(2,2,4);
        state.tapped(3);
        assert state.tap() == 0 && !state.resumeInput(2,true,false);
        assert state.confirm(id,2,true,true) && !state.active(); // Permission update alone is insufficient.
        assert !state.resumeInput(2,false,true) && !state.resumeInput(3,true,true);
        assert state.resumeInput(2,true,true) && state.active() && state.swipe();
        assert !state.grant(2,2,3) && state.allocateEdit(3) == 0;
        state.tapped(4);
        assert state.grant(2,4,6) && state.allocateEdit(6) == 1;
        assert !state.hold(id,1,2,true,true,false);
        assert !state.hold(id+1,1,2,true,true,true);
        assert !state.hold(id,2,2,true,true,true);
        assert !state.hold(id,1,1,true,true,true);
        assert !state.hold(id,1,2,false,true,true) && state.focus() == 6;
        assert state.hold(id,1,2,true,false,true);
        assert state.ready() && state.held() && state.inputPaused() && !state.active();
        assert state.tap() == 0 && state.focus() == 0 && state.outstanding() == 0;
        assert !state.hold(id,1,2,true,false,true) && !state.edited(2,6,1,true);
        assert state.confirm(id,2,true,true) && state.held() && !state.resumeInput(2,true,true);
        assert !state.hold(id,2,2,true,true,false) && !state.hold(id,1,3,true,true,false);
        assert state.hold(id,1,2,true,false,false) && !state.held();
        assert !state.active() && !state.resumeInput(2,true,false);
        assert !state.resumeInput(2,false,true) && state.resumeInput(2,true,true);
        assert !state.swipe() && !state.grant(2,4,6);
        state.pauseInput();
        assert state.hold(id,1,2,true,true,true) && !state.resumeInput(2,true,true);
        assert state.surfaceReset() && !state.held() && !state.resumeInput(2,true,true);
        assert !state.hold(id,1,2,true,true,false);
        state.rendered(2,2);
        assert state.frameToConfirm() == 0;
        state.interrupt();
        assert state.interrupted() && !state.ready();
        assert !state.target(id,2,3,true,true) && !state.target(id,1,2,true,true);
        state.rendered(3,4);
        assert state.target(id,1,3,true,false);
        assert !state.hold(id,1,3,true,false,true);
        state.interrupt(); // Duplicate outage callback must not drop the replacement.
        assert state.frameToConfirm() == 0 && !state.confirm(id,3,true,false);
        assert state.finishInterruption() && !state.active();
        assert state.frameToConfirm() == 4 && state.confirm(id,3,true,false);
        assert state.active() && !state.swipe();
        state.interrupt();
        assert !state.finishInterruption() && !state.ready(); // No replacement, request resume.
        assert state.target(id,1,4,true,true);
        state.rendered(4,5);
        assert state.frameToConfirm() == 5 && state.confirm(id,4,true,true);
        assert state.hold(id,1,4,true,true,true);
        state.suspend(); // Manual pause.
        assert !state.held() && !state.resumeInput(4,true,true) && !state.confirm(id,4,true,true);
        state.interrupt();
        assert state.target(id,1,5,true,true);
        state.rendered(5,6);
        assert !state.surfaceReset() && state.finishInterruption() && state.frameToConfirm() == 0;
        state.rendered(5,7);
        assert state.frameToConfirm() == 7 && state.confirm(id,5,true,true);
        assert state.hold(id,1,5,true,true,true);
        int next = state.select(2);
        assert !state.held() && !state.hold(id,1,5,true,true,false);
        assert !state.resumeInput(5,true,true) && !state.confirm(id,5,true,true);
        assert state.target(next,2,6,false,false);
        state.rendered(6,1);
        assert state.frameToConfirm() == 1 && state.confirm(next,6,false,false);
        state.pauseInput();
        assert state.ready() && !state.hold(next,2,6,true,true,true);
        assert !state.resumeInput(6,true,true) && !state.active();
        state.interrupt();
        assert state.offer(new ControlTarget.Screen[]{a},7,true);
        assert !state.interrupted() && !state.ready() && !state.target(next,2,8,true,true);
    }

    private static void pauseHints() {
        ControlTarget.PauseHint hint = new ControlTarget.PauseHint();
        assert !hint.reveal(1000,true);
        hint.begin(1000,false);
        assert !hint.visible() && !hint.reveal(1550,false);
        hint.clear(); // A quiet recovery leaves no delayed warning.
        assert !hint.reveal(2000,false) && !hint.visible();
        hint.begin(2100,false);
        assert hint.reveal(2110,true) && hint.visible();
        assert !hint.reveal(2120,true); // Repeated touches don't rebuild the overlay.
        hint.clear();
        hint.begin(3000,false);
        assert !hint.reveal(3749,false) && hint.reveal(3750,false);
        assert hint.visible() && !hint.reveal(4000,false);
        hint.clear();
        hint.begin(4100,true);
        assert hint.visible(); // Active input, an editor or an uncertain result.
        hint.clear();
        assert !hint.visible() && !hint.reveal(5100,true);
    }

    private static void automaticSwipe() {
        ControlTarget state = new ControlTarget();
        ControlTarget.Screen a = new ControlTarget.Screen(1,"内建屏",3024,1964,0,0);
        ControlTarget.Screen b = new ControlTarget.Screen(2,"外接屏",2560,1440,-2560,0);
        assert state.offer(new ControlTarget.Screen[]{a,b},1,true);
        int first = state.select(1);
        assert state.target(first,1,2,true,false);
        assert !state.active() && !state.confirm(first,2,true,true);
        state.rendered(2,7);
        assert state.frameToConfirm() == 7 && state.confirm(first,2,true,true);
        assert state.active() && state.swipe();
        state.tapped(11);
        assert state.grant(2,11,1);
        int next = state.select(2);
        assert !state.active() && !state.swipe() && state.focus() == 0;
        assert state.target(next,2,3,true,false);
        state.rendered(3,1);
        assert state.frameToConfirm() == 1 && !state.confirm(first,2,true,true);
        assert state.confirm(next,3,true,true) && state.active() && state.swipe();
        assert state.visible() == 2 && !state.grant(2,11,1);

        // Host can disable swipes alone. Taps and text still target this display.
        assert state.confirm(next,3,true,false) && state.active() && !state.swipe();
        state.tapped(12);
        assert state.grant(3,12,2) && state.allocateEdit(2) == 1;
        assert state.edited(3,2,1,true) && state.matches(3,2);
        assert state.hold(next,2,3,true,false,true) && !state.active() && state.focus() == 0;
        assert state.confirm(next,3,true,true) && !state.active() && !state.resumeInput(3,true,true);
        assert state.hold(next,2,3,true,false,false) && !state.resumeInput(3,true,false);
        assert state.resumeInput(3,true,true) && state.active() && !state.swipe();
    }

    private static void manualKeyboard() {
        ControlTarget state = new ControlTarget();
        ControlTarget.Screen a = new ControlTarget.Screen(1,"内建屏",3024,1964,0,0);
        ControlTarget.Screen b = new ControlTarget.Screen(2,"外接屏",2560,1440,-2560,0);
        assert state.offer(new ControlTarget.Screen[]{a,b},1,true);
        int id = state.select(1);
        assert state.target(id,1,2,true,true);
        assert state.requestKeyboard() == 0;
        state.rendered(2,1);
        assert state.frameToConfirm() == 1 && state.confirm(id,2,true,true);
        assert state.requestKeyboard() == 0; // Older host, automatic grants only.
        assert !state.confirm(id,3,true,true,true) && state.requestKeyboard() == 0;
        assert state.confirm(id,2,true,true,true);
        int first = state.requestKeyboard();
        assert first == 1 && state.tap() == 0 && state.currentSource(0);
        assert state.requestKeyboard() == 0 && !state.grant(2,0,9);
        assert !state.grant(2,first,first,9) && !state.grant(2,first,9);
        assert !state.grant(3,0,first,9) && !state.grant(2,0,first+1,9);
        assert !state.grant(2,0,first,0);
        assert state.revoked(2,0,first,0) == ControlTarget.Revocation.DENIED;
        assert !state.hasSource() && !state.grant(2,0,first,9);

        int second = state.requestKeyboard();
        assert second > first;
        assert !state.focusExpired(1499) && state.focusExpired(1500);
        state.blur(); // Timeout, lost window focus or local cancellation.
        assert !state.focusExpired(1600) && !state.grant(2,0,second,10);
        int third = state.requestKeyboard();
        assert third > second && state.currentSource(57);
        assert state.revoked(2,0,second,0) == ControlTarget.Revocation.STALE;
        assert state.grant(2,0,third,11) && !state.grant(2,0,third,12);
        assert !state.focusExpired(1800); // Confirmed focus outlasts the request.
        assert state.revoked(2,0,third,0) == ControlTarget.Revocation.STALE;
        assert state.requestKeyboard() == 0 && state.allocateEdit(11) == 1;
        assert state.edited(2,11,1,true) && state.allocateEdit(11) == 2;
        assert state.revoked(2,0,third,11) == ControlTarget.Revocation.UNCONFIRMED;
        assert !state.edited(2,11,2,true);

        int fourth = state.requestKeyboard();
        state.tapped(fourth); // Identical numbers in independent namespaces.
        assert !state.currentSource(fourth+1) && state.currentSource(fourth);
        assert !state.grant(2,0,fourth,12);
        assert state.revoked(2,0,fourth,0) == ControlTarget.Revocation.STALE;
        assert state.grant(2,fourth,12);
        state.tapped(42);
        assert state.requestKeyboard() == 0 && state.tap() == 42;
        assert state.revoked(2,42,0) == ControlTarget.Revocation.CLEARED;
        int fifth = state.requestKeyboard();
        assert fifth > fourth && !state.grant(2,42,13);
        assert state.hold(id,1,2,true,true,true) && state.requestKeyboard() == 0;
        assert state.hold(id,1,2,true,true,false) && state.resumeInput(2,true,true);
        assert !state.grant(2,0,fifth,13) && state.swipe();
        int sixth = state.requestKeyboard();
        assert state.grant(2,0,sixth,14);
        state.pauseInput();
        assert !state.hasSource() && state.allocateEdit(14) == 0 && state.requestKeyboard() == 0;
        assert state.resumeInput(2,true,true) && !state.grant(2,0,sixth,14);
        int seventh = state.requestKeyboard();
        int next = state.select(2);
        assert !state.grant(2,0,seventh,15);
        assert state.target(next,2,3,true,false);
        state.rendered(3,1);
        assert state.frameToConfirm() == 1 && state.confirm(next,3,true,false);
        assert state.requestKeyboard() == 0; // Capability never leaks across displays.
        assert state.confirm(next,3,true,false,true);
        int eighth = state.requestKeyboard();
        assert eighth > seventh && !state.grant(2,0,seventh,15) && !state.grant(3,0,seventh,15);
        assert state.grant(3,0,eighth,16) && !state.swipe();
        assert state.surfaceReset() && !state.hasSource() && !state.matches(3,16);
        assert state.target(next,2,4,false,false);
        state.rendered(4,1);
        assert state.frameToConfirm() == 1 && state.confirm(next,4,false,false,true);
        assert state.requestKeyboard() == 0; // Viewing does not imply typing.
    }

    private static void manualOnlyKeyboard() {
        ControlTarget state = new ControlTarget();
        ControlTarget.Screen a = new ControlTarget.Screen(1,"内建屏",3024,1964,0,0);
        ControlTarget.Screen b = new ControlTarget.Screen(2,"外接屏",2560,1440,-2560,0);
        assert state.offer(new ControlTarget.Screen[]{a,b},1,true);
        int id = state.select(1);
        assert state.target(id,1,2,true,true);
        state.rendered(2,1);
        assert state.frameToConfirm() == 1 && state.confirm(id,2,true,true,true,true);
        assert state.manualKeyboard() && state.lastScreenTap() == 0;
        int initial = state.requestKeyboard();
        assert initial > 0 && state.allocateEdit(1) == 0; // No typing before a grant.
        state.tapped(40);
        state.tapped(41);
        assert state.lastScreenTap() == 41 && state.tap() == 0 && !state.hasSource();
        assert !state.grant(2,40,1) && !state.grant(2,41,1) && !state.grant(2,0,initial,1);
        assert !state.focusExpired(2000) && state.swipe();

        // No wait for a UDP response. Only the request includes the tap ID.
        int request = state.requestKeyboard();
        assert request > initial && state.lastScreenTap() == 41;
        assert !state.grant(2,41,request,2) && state.grant(2,0,request,2);
        assert state.allocateEdit(2) == 1 && state.allocateEdit(2) == 2; // Text and backspace.
        assert state.waitForEdits() && state.keyboardAfterEdits();
        assert state.edited(2,2,1,true) && state.outstanding() == 1;
        assert state.requestKeyboard() == 0;
        assert state.edited(2,2,2,true) && state.outstanding() == 0 && state.keyboardAfterEdits();
        state.blur();
        int reopened = state.requestKeyboard();
        assert reopened > request && !state.keyboardAfterEdits() && state.lastScreenTap() == 41;
        assert !state.grant(2,0,request,2) && state.grant(2,0,reopened,3);
        assert state.allocateEdit(2) == 0 && state.allocateEdit(3) == 1;
        assert state.waitForEdits();
        state.cancelKeyboardWait();
        assert !state.keyboardAfterEdits() && state.outstanding() == 1;
        assert state.waitForEdits() && state.hold(id,1,2,true,true,true);
        assert !state.keyboardAfterEdits() && !state.edited(2,3,1,true);
        assert state.hold(id,1,2,true,true,false) && state.resumeInput(2,true,true);
        assert state.lastScreenTap() == 41 && state.manualKeyboard() && !state.hasSource();
        int pending = state.requestKeyboard();
        int next = state.select(2);
        assert state.lastScreenTap() == 0 && !state.manualKeyboard();
        assert state.target(next,2,3,true,true);
        state.rendered(3,1);
        assert state.frameToConfirm() == 1 && state.confirm(next,3,true,true,true,true);
        assert !state.grant(2,0,pending,4) && state.lastScreenTap() == 0;
        assert state.requestKeyboard() > pending;
        state.suspend();
        assert !state.manualKeyboard() && !state.hasSource() && state.requestKeyboard() == 0;
    }

    private static void keyboardRecovery() {
        ControlTarget state = new ControlTarget();
        ControlTarget.Screen a = new ControlTarget.Screen(1,"内建屏",3024,1964,0,0);
        ControlTarget.Screen b = new ControlTarget.Screen(2,"外接屏",2560,1440,-2560,0);
        assert state.offer(new ControlTarget.Screen[]{a,b},1,true);
        int id = state.select(1);
        assert state.target(id,1,2,true,true);
        state.rendered(2,1);
        assert state.frameToConfirm() == 1 && state.confirm(id,2,true,true,true,true);
        state.tapped(19);
        int old = state.requestKeyboard();
        assert state.grant(2,0,old,51);
        assert state.hold(id,1,2,true,true,true);
        assert state.rememberKeyboard(old,51,0,1000,10);
        assert !state.revokedBeforeHold(2,old,51);
        assert !state.canResumeKeyboard(1100,12) && state.allocateEdit(51) == 0;
        assert state.hold(id,1,2,true,true,false) && state.resumeInput(2,true,true);
        assert !state.canResumeKeyboard(1200,11) && state.canResumeKeyboard(1200,12);
        assert state.canResumeKeyboard(2399,12) && !state.canResumeKeyboard(2400,12);
        assert state.previousKeyboard() == old && state.previousFocus() == 51 && state.lastScreenTap() == 19;
        int next = state.requestKeyboard();
        assert next > old && !state.canResumeKeyboard(1300,13);
        assert !state.grant(2,0,old,51) && !state.grant(2,0,next,51);
        assert state.grant(2,0,next,52) && !state.resumingKeyboard();
        assert state.allocateEdit(51) == 0 && state.room(8);

        // Local pause can precede the host hold. A prior unsolicited blur
        // cancels recovery, while a blur during re-verification is expected.
        state.pauseInput();
        assert state.rememberKeyboard(next,52,0,3000,20);
        assert state.revokedBeforeHold(2,next,52) && !state.revokedBeforeHold(2,old,51);
        assert state.hold(id,1,2,true,true,true) && !state.revokedBeforeHold(2,next,52);
        assert state.hold(id,1,2,true,true,false) && state.resumeInput(2,true,true);
        state.blur(); // Touch or explicit dismissal.
        assert !state.canResumeKeyboard(3500,22) && !state.resumingKeyboard();
        int local = state.requestKeyboard();
        assert state.grant(2,0,local,53);
        state.pauseInput();
        assert state.rememberKeyboard(local,53,0,4000,30);
        assert state.resumeInput(2,true,true) && state.canResumeKeyboard(4300,32);
        int resumed = state.requestKeyboard();
        assert !state.revokedBeforeHold(2,local,53);
        assert state.revoked(2,0,local,53) == ControlTarget.Revocation.STALE;
        assert state.grant(2,0,resumed,54);
        assert state.allocateEdit(54) == 1 && !state.room(8);
        state.pauseInput();
        assert !state.rememberKeyboard(resumed,54,1,5000,40);
        assert state.resumeInput(2,true,true) && !state.canResumeKeyboard(5100,42);
        int other = state.requestKeyboard();
        assert state.grant(2,0,other,55);
        state.pauseInput();
        assert state.rememberKeyboard(other,55,0,6000,50);
        state.select(2);
        assert !state.resumingKeyboard() && !state.grant(2,0,other,55);
    }

    private static void keyboardRetry() {
        long now = 1000, due = now + ImeCommit.ShowRetry.DELAY_MS;
        ImeCommit.ShowRetry unseen = new ImeCommit.ShowRetry(now);
        assert unseen.take(due,true) && !unseen.take(due+1,true);
        ImeCommit.ShowRetry dismissed = new ImeCommit.ShowRetry(now);
        dismissed.cancel();
        assert !dismissed.take(due,true);
        ImeCommit.ShowRetry invalid = new ImeCommit.ShowRetry(now);
        assert !invalid.take(due,false) && !invalid.take(due+1,true);
        assert !new ImeCommit.ShowRetry(now).take(due-1,true);
        assert !new ImeCommit.ShowRetry(now).take(now+800,true);
        ImeCommit.ShowRetry reopened = new ImeCommit.ShowRetry(due);
        dismissed.cancel();
        assert reopened.take(due+450,true) && !reopened.take(due+451,true);
    }

    private static void editor() {
        StringBuilder seen = new StringBuilder();
        ImeCommit.Sink sink = new ImeCommit.Sink() {
            public void edit(String op,String text) { seen.append(text == null ? op : text); }
            public void invalid() { seen.append("invalid"); }
            public void dismiss() { seen.append("dismiss"); }
        };
        ImeCommit editor = new ImeCommit(true,sink);
        editor.begin();
        editor.begin();
        editor.commit("bei jing",0);
        editor.end();
        assert !editor.available() && seen.length() == 0;
        editor.end();
        editor.commit("北京",1);
        editor.commit("👨‍👩‍👧‍👦",2);
        editor.commit("\n",20);
        editor.enter(26,true);
        editor.backspace(60,false);
        editor.backspace(65,true);
        editor.revoke();
        editor.commit("旧输入",99);
        assert seen.toString().equals("北京👨‍👩‍👧‍👦newlinebackspace");
        assert !ImeCommit.allowed("\ud800",true) && !ImeCommit.allowed("\n",false);
        assert !ImeCommit.allowed("a\r\nb",false) && !ImeCommit.allowed("a\u0000b",true);
        assert !ImeCommit.allowed(new String(new char[1400]).replace('\0','北'),true);
        assert ImeCommit.allowed(new String(new char[4096]).replace('\0','A'),false);
        ImeCommit line = new ImeCommit(false,sink);
        line.enter(80,true);
        assert seen.toString().endsWith("dismiss");
    }

    private static void context() {
        StringBuilder output = new StringBuilder();
        ImeCommit editor = new ImeCommit(true,new ImeCommit.Sink() {
            public void edit(String op,String text) {
                if (op.equals("shortcut")) output.append('[').append(text).append(']');
                else output.append(text == null ? "-" : text);
            }
            public void invalid() { output.append("!"); }
            public void dismiss() { throw new AssertionError(); }
        });
        assert editor.update("北京",10).equals("北京");
        assert editor.update("北京",11).equals("北京") && output.toString().equals("北京");
        editor.begin();
        assert editor.update("北京huan",12).equals("北京");
        editor.end();
        assert editor.update("北京欢迎",13).equals("北京欢迎");
        assert output.toString().equals("北京欢迎");
        editor.update("北京欢迎你",14);
        editor.update("北京欢迎您",15);
        assert output.toString().equals("北京欢迎你-您");
        for (String cluster : new String[]{"🚀","e\u0301","🇨🇳","👨‍👩‍👧‍👦"}) {
            assert ImeCommit.lastCluster("汉"+cluster) == 1;
            editor.update("北京欢迎您"+cluster,20);
            editor.update("北京欢迎您",21);
            assert output.toString().endsWith(cluster+"-");
        }
        editor.update("北京欢迎您\u0000",30);
        assert output.toString().endsWith("-!");
        String longWord = new String(new char[100]).replace('\0','京');
        String retained = editor.update(longWord,31);
        assert retained.length() == 48 && editor.update(retained+"市",32).equals(retained+"市");
        assert output.toString().endsWith(longWord+"市");
        editor.update("替换超出队列长度",33);
        assert output.toString().endsWith("市!"); // No partial deletion.
        output.setLength(0);
        editor.update("旧",40);
        editor.begin();
        editor.shortcut(ImeCommit.Shortcut.LOCATION);
        editor.update("新",41);
        assert output.toString().equals("旧[location]新");
        output.setLength(0);
        for (ImeCommit.Shortcut key : ImeCommit.Shortcut.values()) editor.shortcut(key);
        assert output.toString().equals("[left][up][down][right][escape][tab][location][selectAll]"
                +"[undo][redo][copy][paste][cut]");
        editor.revoke();
        editor.shortcut(ImeCommit.Shortcut.PASTE);
        assert editor.update("拒绝",99).isEmpty() && output.toString().endsWith("[cut]");
    }

    private static void stream(Invite invite) throws Exception {
        final long client = 0x0123456789abcdefL;
        SessionCipher cipher = new SessionCipher(invite.key,client);
        byte[] record = "{\"n\":1,\"t\":\"hi\"}".getBytes(StandardCharsets.UTF_8);
        byte[] packet = cipher.seal(record);
        assert packet.length == record.length+28 && !Arrays.equals(cipher.seal(record),packet);
        try { cipher.open(packet); throw new AssertionError(); } catch (GeneralSecurityException expected) {}
        for (String role : new String[]{"pad","mac"}) {
            Mac mac = Mac.getInstance("HmacSHA256");
            mac.init(new SecretKeySpec(invite.key.getEncoded(),"HmacSHA256"));
            mac.update(("TLP1/"+role).getBytes(StandardCharsets.US_ASCII));
            byte[] key = mac.doFinal(ByteBuffer.allocate(8).putLong(client).array());
            Cipher peer = Cipher.getInstance("AES/GCM/NoPadding");
            if (role.equals("pad")) {
                peer.init(Cipher.DECRYPT_MODE,new SecretKeySpec(key,"AES"),new GCMParameterSpec(128,packet,0,12));
                assert Arrays.equals(record,peer.doFinal(packet,12,packet.length-12));
            } else {
                peer.init(Cipher.ENCRYPT_MODE,new SecretKeySpec(key,"AES"),new GCMParameterSpec(128,new byte[12]));
                byte[] reply = ByteBuffer.allocate(record.length+28).put(new byte[12]).put(peer.doFinal(record)).array();
                assert Arrays.equals(record,cipher.open(reply));
                reply[16] ^= 1;
                try { cipher.open(reply); throw new AssertionError(); } catch (GeneralSecurityException expected) {}
            }
        }
    }

    private static void udp() throws Exception {
        try (DatagramSocket socket = new DatagramSocket(0,InetAddress.getByName("127.0.0.1"))) {
            socket.setSoTimeout(2000);
            String raw = "TL1|127.0.0.1|"+socket.getLocalPort()+"|"+TEST_KEY;
            Invite invite = new Invite(raw);
            stream(invite);
            LiveWire wire = new LiveWire(invite);
            LinkedBlockingQueue<Integer> states = new LinkedBlockingQueue<>();
            LiveClient client = new LiveClient((state,info,rtt,live,progress) -> {
                if (state == LiveClient.CONNECTED && live) states.add(1);
            });
            try {
                client.enableProduct();
                client.connect(raw);
                DatagramPacket d = new DatagramPacket(new byte[89],89);
                socket.receive(d);
                Frame f = wire.open(d.getData(),d.getLength());
                assert f.type == HELLO && f.position == 3;
                int video = socket.getLocalPort() == 50001 ? 50002 : 50001;
                byte[] downgrade = wire.seal(new Frame(READY,2,false,f.client,1,f.seq,0,video));
                socket.send(new DatagramPacket(downgrade,68,d.getSocketAddress()));
                byte[] accept = wire.seal(new Frame(READY,3,true,f.client,2,f.seq,0,video));
                socket.send(new DatagramPacket(accept,68,d.getSocketAddress()));
                assert states.poll(1,TimeUnit.SECONDS) != null;
                assert !client.canControl(5) && !client.acceptsDown(0);
                client.target(5,true);
                assert client.canControl(5);
                long baseline = client.markKeyboardPause();
                long response = 2;
                for (int round=0; round<6 && client.keyboardHeartbeat()-baseline < 2; round++) {
                    d.setLength(89);
                    socket.receive(d);
                    Frame idle = wire.open(d.getData(),d.getLength());
                    assert idle.type == IDLE;
                    byte[] echo = wire.seal(new Frame(ECHO,0,true,f.client,++response,idle.seq,0,0));
                    socket.send(new DatagramPacket(echo,echo.length,d.getSocketAddress()));
                    assert states.poll(1,TimeUnit.SECONDS) != null;
                }
                assert client.keyboardHeartbeat()-baseline == 2;
                client.pointer(1,3,4,true,.5f,.5f,.5f,.5f);
                assert client.lastTap() == 0;
                client.motion(LiveClient.BEGIN,1,0);
                do {
                    d.setLength(89);
                    socket.receive(d);
                    f = wire.open(d.getData(),d.getLength());
                } while (f.type == IDLE);
                assert f.type == ACTIVE && f.swipeEpoch == 5 && !f.live && f.pointer == null && d.getLength() == 88;
                client.target(0,false);
                assert !client.canControl(5);
            } finally { client.close(); }
        }
    }

    private static void helper() throws Exception {
        Path home = Files.createTempDirectory("tlp1-");
        Path executable = home.resolve("test");
        byte[] bytes = new byte[40];
        Arrays.fill(bytes,(byte)7);
        LinkedBlockingQueue<Integer> received = new LinkedBlockingQueue<>();
        MeshSession session = new MeshSession(new MeshSession.Listener() {
            public void waiting() {}
            public void ready(String local,int video) { received.add(1); }
            public void failed(String error) { received.add(-1); }
            public void session(byte[] packet) { received.add(Arrays.equals(packet,bytes) ? 2 : -2); }
        });
        try {
            Files.write(executable,("#!/bin/sh\n[ \"$TOUCHLAB_SESSION\" = 1 ] || exit 1\nread command\n"
                    +"echo UP\necho READY 30001 30002\nread packet\necho \"$packet\"\nread stop\n")
                    .getBytes(StandardCharsets.US_ASCII));
            assert executable.toFile().setExecutable(true);
            session.enableProduct();
            session.start(executable.toFile(),home.toFile(),new MeshSession.Code(
                    "TL2|relay|30001|192.168.9.2|10.0.0.8|sample_key-123456|"+TEST_KEY));
            assert received.poll(2,TimeUnit.SECONDS) == 1;
            session.send(bytes);
            assert received.poll(2,TimeUnit.SECONDS) == 2;
        } finally {
            session.close();
            assert session.awaitClosed(3000);
            Files.deleteIfExists(executable);
            Files.deleteIfExists(home);
        }
    }

    public static void main(String[] args) throws Exception {
        target();
        recovery();
        inputPause();
        pauseHints();
        automaticSwipe();
        manualKeyboard();
        manualOnlyKeyboard();
        keyboardRecovery();
        keyboardRetry();
        editor();
        context();
        udp();
        helper();
        System.out.println("PASS   TLP1 选屏、渲染回执、会话加密、能力锁定、三指代次、组词、同屏停控、提前换代与未确认输入撤销");
        System.out.println("PASS   TLP1 切屏后自动放行三指、撤销三指后仍可点按和编辑、停控保护");
        System.out.println("PASS   TLP1 手动键盘能力协商、自动点按隔离、拒绝与迟到回执、换屏及停控撤销");
        System.out.println("PASS   TLP1 手动模式点按不弹键盘、同屏点按顺序、编辑确认后重开、换屏及停控清理");
        System.out.println("PASS   TLP1 中文连续联想、字素退格、快捷键隔离、手动键盘两轮心跳续接与超时撤销");
    }
}
