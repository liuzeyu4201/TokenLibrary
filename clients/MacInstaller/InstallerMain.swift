import AppKit

@main @MainActor
struct InstallerMain {
    static func main() {
        let args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-psn_") }
        let interactive = args.isEmpty
        guard interactive || args == ["--install"] || args == ["--verify"] else { exit(2) }
        let application = NSApplication.shared
        application.setActivationPolicy(interactive ? .accessory : .prohibited)
        Task { @MainActor in
            do {
                let installer = MacInstallation(
                    folder: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
                    identifier: "app.tokenlibrary.macos")
                try installer.checkSignature(Bundle.main.bundleURL)
                guard let payload = Bundle.main.url(forResource: "TokenLibrary", withExtension: "zip") else {
                    throw InstallError("安装包中缺少应用文件。")
                }
                if args == ["--verify"] {
                    try installer.verify(payload)
                    print("安装包与应用签名校验通过。")
                    exit(0)
                }
                if interactive {
                    application.activate()
                    let alert = NSAlert()
                    alert.messageText = "安装并打开 TokenLibrary"
                    alert.informativeText = "安装到 ~/Applications/TokenLibrary.app\n\n请先保存当前编辑。安装程序将正常退出旧版，打开新版后清理旧版。书库、笔记和登录设置会保留。"
                    alert.addButton(withTitle: "安装并打开")
                    alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
                    guard alert.runModal() == .alertFirstButtonReturn else { exit(0) }
                }
                try await installer.install(payload)
                print("已安装并打开 \(installer.destination.path)")
                exit(0)
            } catch {
                if interactive {
                    application.activate()
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "安装未完成"
                    alert.informativeText = error.localizedDescription
                    alert.runModal()
                }
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
        }
        application.run()
    }
}
