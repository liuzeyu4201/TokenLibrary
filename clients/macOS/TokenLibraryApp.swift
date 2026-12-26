import SwiftUI
import LibraryCore

@MainActor
final class LibraryAppDelegate: NSObject, NSApplicationDelegate {
    private var closing: UUID?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard closing == nil else { return .terminateLater }
        let editors = EditorWebContent.Coordinator.openEditors.allObjects
        guard !editors.contains(where: { !$0.ready && $0.host.pendingEdit != nil }) else {
            return .terminateCancel
        }
        let writable = editors.filter { $0.ready && !$0.readOnly }
        guard !writable.isEmpty else { return .terminateNow }

        // Give WebKit a chance to persist even the final keystroke before a normal quit.
        let request = UUID()
        closing = request
        func finish(_ saved: Bool) {
            guard closing == request else { return }
            closing = nil
            sender.reply(toApplicationShouldTerminate: saved)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 35) { finish(false) }
        var remaining = writable.count
        for editor in writable {
            editor.flush { saved in
                remaining -= 1
                if !saved || remaining == 0 { finish(saved) }
            }
        }
        return .terminateLater
    }
}

@main
struct TokenLibraryApp: App {
    @NSApplicationDelegateAdaptor(LibraryAppDelegate.self) private var delegate

    init() {
        if CommandLine.arguments.dropFirst().elementsEqual(["--store-home-login"]) {
            guard isatty(STDIN_FILENO) == 0 else { exit(2) }
            do {
                try HomeLogin.provision(FileHandle.standardInput.readDataToEndOfFile())
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("无法将家庭登录信息保存到本机钥匙串。\n".utf8))
                exit(1)
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            TokenLibraryRoot()
        }
        .defaultSize(width: 1100, height: 720)
        .commands {
            LibrarySettingsCommands()
            LibraryActionCommands()
        }
    }
}

private struct LibrarySettingsCommands: Commands {
    @FocusedBinding(\.librarySettings) private var isPresented

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("设置…") { isPresented = true }
                .keyboardShortcut(",", modifiers: .command)
                .disabled(isPresented != false)
        }
    }
}
