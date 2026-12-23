// Run from the project root with swift mac/install.swift [--in-place] dist/TouchLab-Mac-x.y.z.zip
import AppKit
import Foundation
import Security
import Darwin

let fm = FileManager.default
#if INSTALL_TEST
let testRoot = URL(fileURLWithPath:fm.currentDirectoryPath).resolvingSymlinksInPath()
let apps = URL(fileURLWithPath:ProcessInfo.processInfo.environment["TOUCHLAB_TEST_APPS"]!,isDirectory:true).resolvingSymlinksInPath()
precondition(apps.path.hasPrefix(testRoot.path + "/") && testRoot.path.contains("/.build/"))
#else
let apps = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications",isDirectory:true)
#endif
let bundleID = "dev.leo.touchlab"
let dry = CommandLine.arguments.contains("--dry-run")
let inPlace = CommandLine.arguments.contains("--in-place")

struct InstallError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func run(_ path: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath:path)
    process.arguments = arguments
    try process.run()
    process.waitUntilExit()
    if process.terminationStatus != 0 { throw InstallError("执行失败 \(path)") }
}

// Read from disk. Bundle(url:) can cache the previous plist after a path swap.
func version(_ url: URL) -> String? {
    guard let info = try? url.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey]),
          info.isDirectory == true, info.isSymbolicLink == false,
          let data = try? Data(contentsOf:url.appendingPathComponent("Contents/Info.plist")),
          let plist = try? PropertyListSerialization.propertyList(from:data,format:nil) as? [String:Any],
          plist["CFBundleIdentifier"] as? String == bundleID,
          plist["CFBundleExecutable"] as? String == "TouchLab",
          let v = plist["CFBundleShortVersionString"] as? String,
          v.range(of:#"^[0-9]+\.[0-9]+\.[0-9]+$"#,options:.regularExpression) != nil
    else { return nil }
    return v
}

struct Identity {
    let code: SecStaticCode
    let hash: Data
    let adHoc: Bool
    init(_ url: URL, _ identifier: String) throws {
        var item: SecStaticCode?
        var fields: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL,[],&item) == errSecSuccess, let item,
              SecCodeCopySigningInformation(item,SecCSFlags(rawValue:kSecCSSigningInformation),&fields) == errSecSuccess,
              let info = fields as? [String:Any],
              info[kSecCodeInfoIdentifier as String] as? String == identifier,
              let digest = info[kSecCodeInfoUnique as String] as? Data,
              let flags = info[kSecCodeInfoFlags as String] as? NSNumber
        else { throw InstallError("无法核验签名标识 \(identifier)") }
        code = item
        hash = digest
        adHoc = SecCodeSignatureFlags(rawValue:flags.uint32Value).contains(.adhoc)
    }

    func accepts(_ next: Identity) -> Bool {
        if adHoc { return true }
        var rule: SecRequirement?
        return !next.adHoc && SecCodeCopyDesignatedRequirement(code,[],&rule) == errSecSuccess
            && rule != nil && SecStaticCodeCheckValidity(next.code,[],rule) == errSecSuccess
    }
}

func verified(_ app: URL) throws -> [Identity] {
    try run("/usr/bin/codesign",["--verify","--deep","--strict",app.path])
    return try [Identity(app,bundleID),
                Identity(app.appendingPathComponent("Contents/MacOS/TouchProbes"),bundleID+".probes")]
}

func retire(_ url: URL) throws {
    #if INSTALL_TEST
    let bin = apps.deletingLastPathComponent().appendingPathComponent("Trash")
    try fm.createDirectory(at:bin,withIntermediateDirectories:true)
    try fm.moveItem(at:url,to:bin.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent))
    #else
    try fm.trashItem(at:url,resultingItemURL:nil)
    #endif
}

func swap(_ a: URL, _ b: URL) throws {
    guard renamex_np(a.path,b.path,UInt32(RENAME_SWAP)) == 0 else {
        throw InstallError("无法交换新旧副本，已保留原文件。")
    }
}

func install(_ archive: URL) throws {
    let scratch = fm.temporaryDirectory.appendingPathComponent("TouchLabInstall-\(UUID())",isDirectory:true)
    try fm.createDirectory(at:scratch,withIntermediateDirectories:false)
    defer { try? fm.removeItem(at:scratch) }
    try run("/usr/bin/ditto",["-x","-k",archive.path,scratch.path])
    let incoming = scratch.appendingPathComponent("TouchLab.app")
    guard let v = version(incoming), archive.lastPathComponent == "TouchLab-Mac-\(v).zip"
    else { throw InstallError("请使用触界 Mac 主程序的原始版本包。") }
    let candidate = try verified(incoming)
    let hashes = candidate.map(\.hash)
    let files = try fm.fileExists(atPath:apps.path) ? fm.contentsOfDirectory(at:apps,includingPropertiesForKeys:nil) : []
    let fixed = inPlace || files.contains { $0.lastPathComponent == "TouchLab.app" }
    let target = apps.appendingPathComponent(fixed ? "TouchLab.app" : "TouchLab-\(v).app")
    var older = [URL]()
    var installed = false
    var replace = false
    for app in files where app.lastPathComponent.hasPrefix("TouchLab") && app.pathExtension == "app" {
        // Both URLs are children of apps. The enumerator may normalize the
        // parent differently (for example /tmp and /private/tmp).
        let samePath = app.lastPathComponent == target.lastPathComponent
        guard let old = version(app), ["TouchLab.app","TouchLab-\(old).app"].contains(app.lastPathComponent) else {
            if samePath { throw InstallError("目标位置已有其他文件或链接，已保留。") }
            continue
        }
        let order = old.compare(v,options:.numeric)
        if order == .orderedDescending { throw InstallError("个人应用程序目录中已有更高版本 \(old)。") }
        let current = try verified(app)
        guard zip(current,candidate).allSatisfy({ $0.accepts($1) }) else {
            throw InstallError("新版不符合旧版签名要求，已保留旧版。请核对 TOUCHLAB_SIGN_IDENTITY。")
        }
        if order == .orderedSame {
            guard current.map(\.hash) == hashes else { throw InstallError("已有同版本的其他构建，已保留原文件。") }
            if samePath { installed = true; continue }
        }
        if samePath { replace = true }
        older.append(app)
    }
    if !installed && candidate.contains(where:{ $0.adHoc }) {
        print("此版本为临时签名。固定安装位置后，系统仍可能要求重新授权。")
    }
    for url in older { print("旧版将移入废纸篓  \(url.lastPathComponent)") }
    print(installed ? "保留当前副本  \(target.path)" : "准备安装  \(target.path)")
    if dry { return }
    try fm.createDirectory(at:apps,withIntermediateDirectories:true)
    let staged = apps.appendingPathComponent(".TouchLabInstall-\(UUID()).app")
    var temporary = false
    defer { if temporary { try? fm.removeItem(at:staged) } }
    func confirm(_ url: URL) throws {
        guard version(url) == v, try verified(url).map(\.hash) == hashes else {
            throw InstallError("安装副本与发布包不符。")
        }
    }
    if !installed {
        try fm.copyItem(at:incoming,to:staged)
        temporary = true
        try confirm(staged)
    }
    #if !INSTALL_TEST
    for app in NSRunningApplication.runningApplications(withBundleIdentifier:bundleID) {
        guard let url = app.bundleURL, older.contains(where:{ $0.path == url.path }) else { continue }
        _ = app.terminate()
        let deadline = Date().addingTimeInterval(5)
        while !app.isTerminated && Date() < deadline {
            RunLoop.current.run(until:Date().addingTimeInterval(0.1))
        }
        if !app.isTerminated { throw InstallError("旧版仍在运行，原文件未移动。") }
    }
    #endif
    if replace {
        try swap(staged,target)
        temporary = false // staged now holds the old app. Never delete it on a failure.
        do { try confirm(target) }
        catch {
            try swap(staged,target)
            temporary = true
            throw error
        }
        try retire(staged)
    } else if !installed {
        try fm.moveItem(at:staged,to:target)
        temporary = false
        try confirm(target)
    }
    for url in older where url.lastPathComponent != target.lastPathComponent { try retire(url) }
    #if !INSTALL_TEST
    try run("/usr/bin/open",[target.path])
    #endif
}

do {
    let args = CommandLine.arguments.dropFirst().filter { $0 != "--dry-run" && $0 != "--in-place" }
    guard args.count==1,let name = args.first else {
        throw InstallError("用法  swift mac/install.swift [--dry-run] [--in-place] dist/TouchLab-Mac-x.y.z.zip")
    }
    try install(URL(fileURLWithPath:name))
} catch {
    fputs("\(error.localizedDescription)\n",stderr)
    exit(1)
}
