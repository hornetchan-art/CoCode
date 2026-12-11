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
        TaskNotifier.center = tasks
        Self.styleBars()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(browser)
                .environmentObject(tasks)
                .environmentObject(chat)
                .environmentObject(ShortcutBridge.shared)
                // Shortcuts reports back through cocode://shortcut/…; shared bots come as cocode://bot?d=…
                .onOpenURL { url in
                    if !ShortcutBridge.shared.handle(url) { _ = chat.open(url) }
                }
        }
        // iOS wakes the app now and then to check VPS tasks (Settings → Notifications).
        .backgroundTask(.appRefresh(TaskNotifier.refreshID)) { await TaskNotifier.check() }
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
        // A TabView keeps every page alive and only the open one in the window. Its own tab bar is
        // hidden (see tabDock); each page draws a bottom dock (TabDock) that holds the tab row.
        // Keeping all four NavigationStacks on screen at once, in a ZStack, crashed UIKit's layout.
        TabView(selection: $tab) {
            ChatView(tab: $tab).tag(Tab.chat)
            TasksView().tag(Tab.tasks)
            BrowserView().tag(Tab.browser)
            SettingsView().tag(Tab.settings)
        }
        .environment(\.tabSelection, $tab)
        .tint(Theme.ink)
        .foregroundStyle(Theme.ink)
        .preferredColorScheme(.dark)
        .background(Theme.page.ignoresSafeArea())
        .onChange(of: phase) { _, now in
            if now == .active { Task { await tasks.refresh() } }
            // Chats are written a moment after each change; don't lose that moment on suspend.
            if now == .background {
                chat.flush()
                TaskNotifier.schedule()
            }
        }
        .onAppear { KeyboardDismiss.shared.install() }
        // A shared bot is shown in full before it's added: its instructions go to the model.
        .sheet(item: $chat.incomingBot) { bot in
            BotForm(bot: bot, title: L.t("添加分享的 Bot", "Add a shared bot")) { saved in
                chat.bots.append(saved)
                tab = .chat
            }
        }
        .task {
            KeyboardDismiss.shared.install()
            await tasks.refresh()
            await chat.loadModels()
        }
    }
}
