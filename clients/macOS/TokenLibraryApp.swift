import SwiftUI
import LibraryCore

@main
struct TokenLibraryApp: App {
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
        .commands { LibrarySettingsCommands() }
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
