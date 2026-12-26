// Run with make mac-install-test in a logged-in Mac session. The fixture is
// this executable copied into a temporary bundle with a unique identity.
import AppKit

@main @MainActor
struct Smoke {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if Bundle.main.bundleIdentifier?.hasPrefix("app.tokenlibrary.installtest.") == true {
            if Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String == "3" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { exit(3) }
            }
        } else {
            Task { @MainActor in
                do { try await exercise(); exit(0) }
                catch { print("FAILED", error.localizedDescription); exit(1) }
            }
        }
        app.run()
    }

    static func exercise() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("installer-test-\(UUID().uuidString)")
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        let id = "app.tokenlibrary.installtest." + UUID().uuidString
        let installer = MacInstallation(folder: root.appendingPathComponent("Applications"), identifier: id)
        func running() -> [NSRunningApplication] {
            NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { !$0.isTerminated }
        }
        defer {
            for app in running() { app.terminate() }
            try? files.removeItem(at: root)
        }
        func tool(_ executable: String, _ arguments: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/" + executable)
            p.arguments = arguments
            try p.run()
            p.waitUntilExit()
            precondition(p.terminationStatus == 0)
        }
        func fixture(_ version: String, badSignature: Bool = false) throws -> URL {
            let dir = root.appendingPathComponent(version + "/TokenLibrary.app")
            let mac = dir.appendingPathComponent("Contents/MacOS")
            try files.createDirectory(at: mac, withIntermediateDirectories: true)
            try files.copyItem(at: Bundle.main.executableURL!, to: mac.appendingPathComponent("TokenLibrary"))
            let plist = ["CFBundleIdentifier": id, "CFBundleVersion": version, "CFBundleExecutable": "TokenLibrary",
                         "CFBundlePackageType": "APPL", "LSUIElement": true] as [String: Any]
            let url = dir.appendingPathComponent("Contents/Info.plist")
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)
            try tool("codesign", ["--force", "--sign", "-", dir.path])
            if badSignature { try (Data(contentsOf: url) + Data(" ".utf8)).write(to: url) }
            let archive = root.appendingPathComponent(version + ".zip")
            try tool("ditto", ["-c", "-k", "--keepParent", dir.path, archive.path])
            return archive
        }
        func check(_ version: String) throws -> pid_t {
            let list = running()
            precondition(list.count == 1 && list[0].isFinishedLaunching)
            let url = installer.destination.appendingPathComponent("Contents/Info.plist")
            let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as! [String: Any]
            precondition(plist["CFBundleVersion"] as? String == version)
            let entries = try files.contentsOfDirectory(atPath: installer.folder.path)
            precondition(entries == ["TokenLibrary.app"])
            return list[0].processIdentifier
        }
        try await installer.install(fixture("1"))
        let first = try check("1")
        try await installer.install(fixture("2"))
        let second = try check("2")
        precondition(first != second)
        print("PASS first install, replacement, relaunch, cleanup")
        do {
            try await installer.install(fixture("4", badSignature: true))
            fatalError("damaged app accepted")
        } catch let error as InstallError {
            precondition(error.message.contains("签名"))
        }
        let unchanged = try check("2")
        precondition(unchanged == second)
        print("PASS bad candidate rejected before quit")
        do {
            try await installer.install(fixture("3"))
            fatalError("startup crash not detected")
        } catch let error as InstallError {
            precondition(error.message.contains("已恢复旧版"))
        }
        let restored = try check("2")
        precondition(restored != second)
        print("PASS automatic rollback and relaunch")
    }
}
