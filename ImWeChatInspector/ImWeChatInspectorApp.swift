import SwiftUI
import AppKit

@main
struct ImWeChatInspectorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        let arguments = CommandLine.arguments
        if arguments.contains("--selftest") {
            exit(SelfTest.run())
        }
        if let index = arguments.firstIndex(of: "--snapshot"), index + 1 < arguments.count {
            let path = arguments[index + 1]
            let page = arguments.contains("--page-table") ? "table"
                : arguments.contains("--page-emoji") ? "emoji"
                : arguments.contains("--page-capture") ? "capture"
                : arguments.contains("--page-databases") ? "databases"
                : arguments.contains("--page-settings") ? "settings"
                : arguments.contains("--page-root-databases") ? "root-databases"
                : arguments.contains("--page-root") ? "root" : "overview"
            WorkspaceModel.shared.bootstrap()
            let app = NSApplication.shared
            app.setActivationPolicy(.regular)

            let content: AnyView
            switch page {
            case "table":
                let entry = CatalogScanner.scan(dataRoot: WorkspaceModel.shared.dataRoot ?? URL(fileURLWithPath: "/"))
                    .first { $0.relativePath.hasSuffix("message/message_0_decrypted.db") }
                var tableName = ""
                if let entry, let db = try? SQLiteDatabase(path: entry.url.path),
                   let table = (try? db.tables())?.first(where: { $0.name.hasPrefix("Msg_") }) {
                    tableName = table.name
                }
                content = AnyView(TableBrowserView(database: entry ?? DatabaseEntry(url: URL(fileURLWithPath: "/"), relativePath: ""), tableName: tableName))
            case "emoji":
                content = AnyView(EmojiGridView(model: WorkspaceModel.shared))
            case "capture":
                content = AnyView(CaptureView(model: WorkspaceModel.shared))
            case "databases":
                content = AnyView(DatabaseOverviewView(model: WorkspaceModel.shared))
            case "settings":
                content = AnyView(SettingsView())
            case "root":
                content = AnyView(RootView())
            case "root-databases":
                content = AnyView(RootView(selection: .databases, databasesExpanded: true))
            default:
                content = AnyView(OverviewView(model: WorkspaceModel.shared))
            }

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "snapshot"
            window.contentViewController = NSHostingController(rootView: content.frame(width: 1180, height: 760))
            window.ignoresMouseEvents = true
            window.makeKeyAndOrderFront(nil)
            app.activate(ignoringOtherApps: true)

            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                if let view = window.contentView {
                    let rect = view.bounds
                    if let rep = view.bitmapImageRepForCachingDisplay(in: rect) {
                        view.cacheDisplay(in: rect, to: rep)
                        if let png = rep.representation(using: .png, properties: [:]) {
                            try? png.write(to: URL(fileURLWithPath: path))
                            print("wrote \(path) \(Int(rect.width))x\(Int(rect.height))")
                        } else {
                            print("encode failed")
                        }
                    } else {
                        print("bitmap rep failed")
                    }
                }
                exit(0)
            }
            app.run()
            exit(0)
        }
    }

    var body: some Scene {
        WindowGroup("I'm WeChat Inspector") {
            RootView()
                .frame(minWidth: 1040, minHeight: 660)
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        CaptureService.shared.cancel()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
