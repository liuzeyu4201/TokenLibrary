import AppKit
import Darwin

struct InstallError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

@MainActor
struct MacInstallation {
    let folder: URL
    let identifier: String
    var destination: URL { folder.appendingPathComponent("TokenLibrary.app", isDirectory: true) }
    private let files = FileManager.default

    private func run(_ name: String, _ arguments: [String], failure: String) throws {
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/usr/bin/" + name)
        command.arguments = arguments
        try command.run()
        command.waitUntilExit()
        guard command.terminationStatus == 0 else { throw InstallError(failure) }
    }

    func checkSignature(_ app: URL) throws {
        try run("codesign", ["--verify", "--deep", "--strict", app.path],
                failure: "签名校验失败，请重新获取本机生成的安装包。")
    }

    private func validate(_ app: URL) throws {
        let attributes = try files.attributesOfItem(atPath: app.path)
        let plist = app.appendingPathComponent("Contents/Info.plist")
        let executable = app.appendingPathComponent("Contents/MacOS/TokenLibrary")
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == identifier,
              info["CFBundleExecutable"] as? String == "TokenLibrary",
              files.isExecutableFile(atPath: executable.path) else {
            throw InstallError("无法确认 \(app.path) 是本机的 TokenLibrary，已停止安装。")
        }
        try checkSignature(app)
    }

    private func unpack(_ payload: URL, in directory: URL) throws -> URL {
        try run("ditto", ["-x", "-k", payload.path, directory.path], failure: "安装包解压失败。")
        let app = directory.appendingPathComponent("TokenLibrary.app", isDirectory: true)
        try validate(app)
        return app
    }

    func verify(_ payload: URL) throws {
        let temporary = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: temporary) }
        _ = try unpack(payload, in: temporary)
    }

    private var running: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: identifier).filter { !$0.isTerminated }
    }

    private func atDestination(_ application: NSRunningApplication) -> Bool {
        application.bundleURL?.resolvingSymlinksInPath().path == destination.resolvingSymlinksInPath().path
    }

    private func quit(_ applications: [NSRunningApplication]) async throws {
        guard applications.allSatisfy(atDestination) else {
            throw InstallError("其他位置正在运行 TokenLibrary。请保存并退出那个副本，然后重试。")
        }
        for app in applications where !app.isTerminated {
            guard app.terminate() || app.isTerminated else { throw InstallError("请先保存内容并正常退出 TokenLibrary。") }
        }
        for _ in 0..<400 {
            if applications.allSatisfy(\.isTerminated) && running.isEmpty { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw InstallError("TokenLibrary 还没有退出。请检查待保存的笔记和弹窗，再重试。")
    }

    private func launch() async throws {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let app = try await NSWorkspace.shared.openApplication(at: destination, configuration: config)
        for _ in 0..<200 {
            if app.isTerminated { break }
            if app.isFinishedLaunching && app.bundleIdentifier == identifier && atDestination(app) {
                try await Task.sleep(for: .seconds(2))
                if !app.isTerminated && running.map(\.processIdentifier) == [app.processIdentifier] { return }
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw InstallError("未能确认新进程已经从安装目录启动。")
    }

    // Both URLs are on the same volume. During an update the old app is always
    // present either at its original path or in the private staging directory.
    private func move(_ from: URL, _ to: URL, swap: Bool) throws {
        guard renamex_np(from.path, to.path, UInt32(swap ? RENAME_SWAP : RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func install(_ payload: URL) async throws {
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let lock = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard lock >= 0 else { throw InstallError("无法访问安装目录 \(folder.path)。") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw InstallError("已有安装任务正在执行。") }

        let staging = folder.appendingPathComponent(".TokenLibrary-\(UUID().uuidString)")
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var keepBackup = false
        defer { if !keepBackup { try? files.removeItem(at: staging) } }
        let candidate = try unpack(payload, in: staging)
        let replacing = files.fileExists(atPath: destination.path)
        if replacing { try validate(destination) }
        let previous = running
        try await quit(previous)
        do {
            try move(candidate, destination, swap: replacing)
        } catch {
            if replacing && !previous.isEmpty { try? await launch() }
            throw error
        }

        do {
            try await launch()
        } catch let launchError {
            do {
                try await quit(running)
                try move(destination, candidate, swap: replacing)
            } catch {
                keepBackup = replacing
                let recovery = replacing ? "旧版保留在 \(candidate.path)。" : "请检查安装目录。"
                throw InstallError("无法自动回退。\(recovery)\n\(error.localizedDescription)")
            }
            if replacing && !previous.isEmpty {
                do { try await launch() }
                catch { throw InstallError("已恢复旧版，请手动打开 \(destination.path)。") }
            }
            let status = replacing ? "已恢复旧版。" : "已撤销首次安装。"
            throw InstallError("新版未能正常打开，\(status)\n\(launchError.localizedDescription)")
        }
    }
}
