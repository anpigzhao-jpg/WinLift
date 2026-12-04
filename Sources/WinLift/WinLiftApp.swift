import AppKit
import SwiftUI

@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model?.requestTermination() == false ? .terminateCancel : .terminateNow
    }
}

@main
@MainActor
struct WinLiftApp: App {
    @NSApplicationDelegateAdaptor(ApplicationDelegate.self) private var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            MainView(model: model)
                .onAppear { delegate.model = model }
                .onOpenURL { model.importFiles([$0]) }
                .frame(minWidth: 860, minHeight: 620)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1000, height: 700)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("添加 EXE…", action: model.chooseFiles).keyboardShortcut("o")
            }
            CommandGroup(replacing: .appSettings) {
                Button("运行设置…") { model.showSettings = true }.keyboardShortcut(",")
            }
        }
    }
}
