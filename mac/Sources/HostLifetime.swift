import AppKit

@MainActor
final class HostLifetime: NSObject, NSApplicationDelegate {
    // A SwiftUI Window scene can terminate when its only window is ordered
    // out. The product's menu bar must stay alive after local approval.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        CommandLine.arguments.contains("--lab")
    }
}
