import AppKit
import SwiftUI

// Run as a separate process. Hiding the only Window used to exit successfully,
// so the runner must see the final marker as well as a zero exit code.
@main
struct HostLifetimeTest: App {
    @NSApplicationDelegateAdaptor(HostLifetime.self) private var lifetime
    private static let title = "触界 · 窗口自检"

    init() {
        DispatchQueue.main.asyncAfter(deadline:.now()+5) { exit(2) }
    }

    var body: some Scene {
        Window(Self.title,id:"main") {
            Text("临时窗口").padding().onAppear {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.25) {
                    guard let window = NSApp.windows.first(where:{ $0.title == Self.title }),
                          window.isVisible else { exit(3) }
                    window.orderOut(nil)
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.75) {
                        guard NSApp.isRunning, !window.isVisible else { exit(4) }
                        window.makeKeyAndOrderFront(nil)
                        guard window.isVisible else { exit(5) }
                        print("PASS   授权后隐藏唯一窗口，保持进程并可重新打开")
                        fflush(stdout)
                        exit(0)
                    }
                }
            }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
    }
}
