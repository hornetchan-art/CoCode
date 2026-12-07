import SwiftUI
import UIKit

@main
struct CoCodeApp: App {
    @StateObject private var browser: BrowserController
    @StateObject private var tasks: TaskCenter
    @StateObject private var chat: ChatEngine

    init() {
        CrashLog.install()
        let browser = BrowserController()
        let tasks = TaskCenter()
        _browser = StateObject(wrappedValue: browser)
        _tasks = StateObject(wrappedValue: tasks)
        _chat = StateObject(wrappedValue: ChatEngine(browser: browser, tasks: tasks))
        Self.styleBars()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(browser)
                .environmentObject(tasks)
                .environmentObject(chat)
                .environmentObject(ShortcutBridge.shared)
                // Shortcuts reports back through cocode://shortcut/…
                .onOpenURL { ShortcutBridge.shared.handle($0) }
        }
    }

    private static func styleBars() {
        let nav = UINavigationBarAppearance()
        nav.configureWithOpaqueBackground()
        nav.backgroundColor = UIColor(Theme.page)
        nav.shadowColor = .clear
        nav.titleTextAttributes = [.foregroundColor: UIColor(Theme.ink)]
        nav.largeTitleTextAttributes = [.foregroundColor: UIColor(Theme.ink)]
        UINavigationBar.appearance().standardAppearance = nav
        UINavigationBar.appearance().scrollEdgeAppearance = nav
        UINavigationBar.appearance().tintColor = UIColor(Theme.ink)
    }
}

struct RootView: View {
    enum Tab: Hashable { case chat, tasks, browser, settings }

    @EnvironmentObject private var chat: ChatEngine
    @EnvironmentObject private var tasks: TaskCenter
    @State private var tab: Tab = .chat
    @Environment(\.scenePhase) private var phase

    var body: some View {
        // Every page stays alive, as with a TabView, so drafts and scroll positions survive a switch.
        // Each page draws its own bottom dock (TabDock), which holds the tab row.
        ZStack {
            ChatView(tab: $tab).page(tab == .chat)
            TasksView().page(tab == .tasks)
            BrowserView().page(tab == .browser)
            SettingsView().page(tab == .settings)
        }
        .environment(\.tabSelection, $tab)
        .tint(Theme.ink)
        .foregroundStyle(Theme.ink)
        .preferredColorScheme(.dark)
        .background(Theme.page.ignoresSafeArea())
        .onChange(of: phase) { _, now in
            if now == .active { Task { await tasks.refresh() } }
        }
        .onAppear { KeyboardDismiss.shared.install() }
        .task {
            KeyboardDismiss.shared.install()
            await tasks.refresh()
            await chat.loadModels()
        }
    }
}
