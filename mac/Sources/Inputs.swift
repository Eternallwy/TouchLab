import Foundation
import Carbon
import CoreGraphics

enum Languages {
    static let abc = "com.apple.keylayout.ABC"
    static let chinese = "com.apple.inputmethod.SCIM.ITABC"

    private static func identifier(_ input: TISInputSource) -> String {
        guard let ptr = TISGetInputSourceProperty(input, kTISPropertyInputSourceID) else { return "" }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }
    static var current: String {
        guard let now = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return "" }
        return identifier(now)
    }
    private static func source(_ id: String) -> TISInputSource? {
        let props = [kTISPropertyInputSourceIsSelectCapable as String:true]
        guard let inputs = TISCreateInputSourceList(props as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] else { return nil }
        return inputs.first { identifier($0) == id }
    }
    static func name(_ id: String) -> String {
        if id == abc { return "ABC" }
        if id == chinese { return "简体拼音" }
        return id.isEmpty ? "无法读取" : "其他输入源"
    }
    static func installed(_ id: String) -> Bool { source(id) != nil }
    static func select(_ id: String) -> Bool {
        guard !id.isEmpty, let input = source(id) else { return false }
        return TISSelectInputSource(input) == noErr
    }
    static func report() -> String {
        "当前输入源  \(name(current))\nABC  \(installed(abc) ? "已启用" : "未发现")    简体拼音  \(installed(chinese) ? "已启用" : "未发现")"
    }
}
