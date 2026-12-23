// Cosmetic workload only. It never requests keyboard focus or accepts input.
import AppKit
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
guard let target = NSScreen.screens.first(where: { screen in
    guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
    return CGDisplayIsBuiltin(id.uint32Value) != 0
}) else { exit(2) }
let a = target.visibleFrame
let window = NSPanel(contentRect: NSRect(x: a.midX-228, y: a.maxY-57, width: 456, height: 42),
                     styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
window.isReleasedWhenClosed = false
window.ignoresMouseEvents = true
window.level = .floating
window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
window.hidesOnDeactivate = false
final class Pulse: NSView {
    var x: CGFloat = 0
    override func draw(_ rect: NSRect) {
        NSColor(calibratedRed: 0.03, green: 0.19, blue: 0.21, alpha: 1).setFill()
        bounds.fill()
        ("触界 · 画面测试" as NSString).draw(at: NSPoint(x: 14,y: 11),
            withAttributes: [.font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: NSColor.white])
        NSColor(calibratedRed: 0.29, green: 0.89, blue: 0.73, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: x,y: 6,width: 22,height: 30), xRadius: 5,yRadius: 5).fill()
    }
}
let view = Pulse(frame: NSRect(x: 0,y: 0,width: 456,height: 42))
window.contentView = view
window.orderFrontRegardless()
let parent = getppid()
let start = ProcessInfo.processInfo.systemUptime
var frames = 0
_ = Timer.scheduledTimer(withTimeInterval: 1.0/120, repeats: true) { _ in
    let now = ProcessInfo.processInfo.systemUptime
    if getppid() != parent { exit(1) }
    if now-start >= 42 {
        print("end", now, frames)
        fflush(stdout)
        app.terminate(nil)
        return
    }
    let t = (now-start).truncatingRemainder(dividingBy: 1.6)/0.8
    view.x = 128 + 292*(t < 1 ? t : 2-t)
    view.needsDisplay = true
    view.displayIfNeeded()
    if frames == 0 { print("draw",now,frames); fflush(stdout) }
    frames += 1
}
app.run()
