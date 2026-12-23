import AppKit
import QuartzCore
import SwiftUI

struct DragInput: NSViewRepresentable {
    let run: Session
    let span: Double

    func makeNSView(context: Context) -> DragInputView {
        let view = DragInputView()
        view.run = run
        view.span = span
        return view
    }
    func updateNSView(_ view: DragInputView, context: Context) {
        view.span = span
        if !run.trackingPointer { view.endSampling() }
    }
    static func dismantleNSView(_ view: DragInputView, coordinator: ()) {
        view.cancelTracking()
    }
}

// This NSView receives only left-button sequences originating on the pad.
// A trackpad click-drag follows the same path. No global event monitor or tap.
final class DragInputView: NSView {
    weak var run: Session?
    var span = 0.0
    // The preview harness supplies screen samples without moving the real pointer.
    var screenPoint: () -> CGPoint = { NSEvent.mouseLocation }
    private var link: CADisplayLink?
    private var lastSample = 0.0
    private var pressTime: TimeInterval = 0
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window, let run, !run.playing else { return }
        if run.trackingPointer { cancelTracking(.nextPress) }
        // Preserve the physical press even when a fast flick queues several events.
        // Quartz and AppKit share the global x axis, but their y axes differ.
        var anchor = window.convertPoint(toScreen:event.locationInWindow)
        if !run.vertical, let x = event.cgEvent?.location.x, x.isFinite { anchor.x = x }
        guard run.press(at:anchor,span:span) else { return }
        pressTime = event.timestamp
        lastSample = 0
        let link = displayLink(target:self,selector:#selector(refresh))
        let hz = Float(min(120, max(60, window.screen?.maximumFramesPerSecond ?? 60)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum:30,maximum:hz,preferred:hz)
        link.add(to:.main,forMode:.common)
        self.link = link
    }

    // Use the newest screen-space position, not a backlog of deltas in the
    // moving window. Take the first event immediately, then follow the display.
    override func mouseDragged(with event: NSEvent) {
        if lastSample == 0 || CACurrentMediaTime() - lastSample > 0.020 { refresh() }
    }

    @objc private func refresh() {
        guard let run, run.trackingPointer else { endSampling(); return }
        guard let window else { cancelTracking(); return }
        lastSample = CACurrentMediaTime()
        run.samplePointer(at:screenPoint(), buttonDown:NSEvent.pressedMouseButtons & 1 != 0,
                          active:NSApp.isActive && window.isKeyWindow && window.isVisible && !window.isMiniaturized,
                          now:lastSample)
        if !run.trackingPointer { endSampling() }
    }

    override func mouseUp(with event: NSEvent) {
        guard event.timestamp >= pressTime, run?.trackingPointer == true else { return }
        endSampling()
        guard let window else { cancelTracking(); return }
        // The window can be part way through a Space transition at mouseUp.
        // Keep its converted point for comparison only on horizontal drags.
        let screen = screenPoint()
        run?.mouseReleased(screen:screen, window:window.convertPoint(toScreen:event.locationInWindow),
                           eventX:event.cgEvent?.location.x, timestamp:event.timestamp, now:CACurrentMediaTime())
    }

    func endSampling() {
        link?.invalidate()
        link = nil
    }
    func cancelTracking(_ reason: GestureFinish = .removed) {
        endSampling()
        if let run, run.trackingPointer { run.stop(reason) }
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { cancelTracking() }
        super.viewWillMove(toWindow:newWindow)
    }
}
