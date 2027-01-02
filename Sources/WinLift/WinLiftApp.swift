import AppKit
import SwiftUI
import WinLiftCore

@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    weak var mainWindow: NSWindow?
    var openMainWindow: (() -> Void)?

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        !showMainWindow()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidBecomeActive(_ notification: Notification) {
        model?.setPreviewActive(true)
        model?.refreshVisibleLibrary(checkSteamUninstalls: true)
    }
    func applicationDidResignActive(_ notification: Notification) {
        model?.setPreviewActive(false)
        model?.pauseLibraryScanning()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model?.requestTermination() == false ? .terminateCancel : .terminateNow
    }

    @discardableResult
    func showMainWindow() -> Bool {
        let app = NSApplication.shared
        if app.isHidden { app.unhide(nil) }
        if let window = mainWindow, window.isVisible || window.isMiniaturized {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else if let openMainWindow {
            openMainWindow()
        } else {
            return false
        }
        if #available(macOS 14, *) { app.activate() }
        else { app.activate(ignoringOtherApps: true) }
        return true
    }
}

@main
@MainActor
enum WinLiftEntry {
    static func main() {
        if #available(macOS 13, *) { WinLiftApp.main() }
        else { LegacyWinLiftApp.main() }
    }
}

@available(macOS 13, *)
@MainActor
struct WinLiftApp: App {
    fileprivate static let mainWindowID = "winlift-main"
    @NSApplicationDelegateAdaptor(ApplicationDelegate.self) private var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup(id: Self.mainWindowID) {
            LauncherWindow(model: model, delegate: delegate)
                .modifier(WindowOpener(delegate: delegate))
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1000, height: 700)
        .commands { LauncherCommands(model: model, delegate: delegate) }
    }
}

@MainActor
private struct LegacyWinLiftApp: App {
    @NSApplicationDelegateAdaptor(ApplicationDelegate.self) private var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            LauncherWindow(model: model, delegate: delegate)
        }
        .windowStyle(HiddenTitleBarWindowStyle())
        .commands { LauncherCommands(model: model, delegate: delegate) }
    }
}

@MainActor
private struct LauncherCommands: Commands {
    @ObservedObject var model: AppModel
    let delegate: ApplicationDelegate
    var body: some Commands {
        CommandMenu(AppLanguage.text("语言", "Language")) {
            Picker(AppLanguage.text("界面语言", "Interface Language"), selection: $model.language) {
                ForEach(AppLanguage.allCases, id: \.self) { Text($0.name).tag($0) }
            }.pickerStyle(InlinePickerStyle()).disabled(model.workspaceOpening)
        }
        CommandGroup(replacing: .newItem) {
            Button(AppLanguage.text("添加 EXE…", "Add EXE…"), action: model.chooseFiles).keyboardShortcut("o")
            Button(AppLanguage.text("添加游戏文件夹…", "Add Game Folder…"), action: model.chooseGameFolder)
                .disabled(model.workspaceOpening)
            Button(AppLanguage.text("添加扫描文件夹…", "Add Scan Folder…"), action: model.chooseScanFolder)
                .disabled(model.libraryScanMode == .off || model.workspaceOpening)
        }
        CommandGroup(replacing: .appSettings) {
            Button(AppLanguage.text("运行设置…", "Run Settings…")) {
                delegate.showMainWindow()
                model.showSettings = true
            }.keyboardShortcut(",").disabled(model.workspaceOpening)
        }
        CommandGroup(after: .windowArrangement) {
            Button(AppLanguage.text("显示主窗口", "Show Main Window")) { delegate.showMainWindow() }
                .keyboardShortcut("1", modifiers: .command)
        }
    }
}

@MainActor
private struct LauncherWindow: View {
    @ObservedObject var model: AppModel
    let delegate: ApplicationDelegate

    init(model: AppModel, delegate: ApplicationDelegate) {
        self.model = model
        self.delegate = delegate
    }

    var body: some View {
        MainView(model: model)
            .environment(\.locale, model.language.locale)
            .background(WindowObserver(delegate: delegate, title: "WinLift"))
            .onAppear {
                delegate.model = model
                model.setPreviewActive(NSApp.isActive)
                model.refreshVisibleLibrary()
            }
            .onDisappear { model.pauseLibraryScanning() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
                if let window = notification.object as? NSWindow, window === delegate.mainWindow {
                    model.refreshVisibleLibrary()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { notification in
                if let window = notification.object as? NSWindow, window === delegate.mainWindow {
                    model.pauseLibraryScanning()
                }
            }
            .onOpenURL { model.importFiles([$0]) }
            .frame(minWidth: 860, minHeight: 620)
            .preferredColorScheme(.dark)
    }
}

@MainActor
private struct WindowObserver: NSViewRepresentable {
    let delegate: ApplicationDelegate
    let title: String

    func makeNSView(context: Context) -> Attachment {
        let view = Attachment()
        view.delegate = delegate
        view.title = title
        return view
    }

    func updateNSView(_ view: Attachment, context: Context) { view.title = title }

    final class Attachment: NSView {
        weak var delegate: ApplicationDelegate?
        var title = "" { didSet { window?.title = title } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                delegate?.mainWindow = window
                window.title = title
            }
        }
    }
}

@available(macOS 13, *)
private struct WindowOpener: ViewModifier {
    let delegate: ApplicationDelegate
    @Environment(\.openWindow) private var openWindow
    func body(content: Content) -> some View {
        content.onAppear {
            delegate.openMainWindow = { [openWindow] in openWindow(id: WinLiftApp.mainWindowID) }
        }
    }
}
