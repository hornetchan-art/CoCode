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
        let tab = UITabBarAppearance()
        tab.configureWithOpaqueBackground()
        tab.backgroundColor = UIColor(Theme.deep)
        // No line on top: the chat and task composers run straight into the tab bar.
        tab.shadowColor = .clear
        let item = UITabBarItemAppearance()
        item.normal.iconColor = UIColor(Theme.haze)
        item.normal.titleTextAttributes = [.foregroundColor: UIColor(Theme.haze)]
        item.selected.iconColor = UIColor(Theme.ink)
        item.selected.titleTextAttributes = [.foregroundColor: UIColor(Theme.ink)]
        tab.stackedLayoutAppearance = item
        tab.inlineLayoutAppearance = item
        tab.compactInlineLayoutAppearance = item
        UITabBar.appearance().standardAppearance = tab
        UITabBar.appearance().scrollEdgeAppearance = tab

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
        TabView(selection: $tab) {
            ChatView(tab: $tab)
                .tabItem { Label(L.t("对话", "Chat"), systemImage: "bubble.left.and.bubble.right") }
                .tag(Tab.chat)
            TasksView()
                .tabItem { Label(L.t("任务", "Tasks"), systemImage: "terminal") }
                .badge(tasks.waitingCount)
                .tag(Tab.tasks)
            BrowserView()
                .tabItem { Label(L.t("浏览器", "Browser"), systemImage: "safari") }
                .tag(Tab.browser)
            SettingsView()
                .tabItem { Label(L.t("设置", "Settings"), systemImage: "gearshape") }
                .tag(Tab.settings)
        }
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
