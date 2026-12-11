import SwiftUI

/// The in-app browser. Same page the chat assistant reads and clicks.
struct BrowserView: View {
    @EnvironmentObject private var browser: BrowserController
    @EnvironmentObject private var chat: ChatEngine
    @State private var address = ""
    @FocusState private var editing: Bool

    var body: some View {
        // In a NavigationStack like the other pages, so the hidden tab bar (tabDock) applies the same way.
        NavigationStack {
            page.toolbar(.hidden, for: .navigationBar)
        }
    }

    /// The top bar comes first; the web view is only made once a page is opened.
    private var page: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { browser.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!browser.canGoBack)
                    .accessibilityLabel(L.t("后退", "Back"))
                TextField(L.t("网址或搜索", "URL or search"), text: $address)
                    .keyboardType(.webSearch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($editing)
                    .onSubmit { browser.open(address) }
                    .fieldStyle()
                Button { browser.isLoading ? browser.stopLoading() : browser.reload() } label: {
                    Image(systemName: browser.isLoading ? "xmark" : "arrow.clockwise")
                }
                .accessibilityLabel(browser.isLoading ? L.t("停止", "Stop") : L.t("重新加载", "Reload"))
                Button { browser.setPrivate(!browser.isPrivate) } label: {
                    Image(systemName: browser.isPrivate ? "eye.slash.fill" : "eye.slash")
                }
                .foregroundStyle(browser.isPrivate ? Theme.pink : Theme.ink)
                .accessibilityLabel(browser.isPrivate ? L.t("退出无痕模式", "Leave incognito") : L.t("无痕模式", "Incognito"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Theme.deep)

            ZStack(alignment: .bottom) {
                if browser.hasPage {
                    WebViewHost(controller: browser).id(browser.isPrivate)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        DotGlobe()
                            .frame(width: 200, height: 200)
                            .frame(maxWidth: .infinity)
                            .padding(.bottom, 8)
                        Text(L.t("浏览器", "Browser")).font(Theme.display(34))
                        Text(L.t("你可以自己浏览，也可以在“对话”里让我操作这个页面。需要登录的网站，在这里登录一次就会记住。密码和支付信息请你自己填。",
                                 "Browse here yourself, or ask in Chat and I'll work on this page. Sign in to sites here once and they stay signed in. Type passwords and payment details yourself."))
                            .font(Theme.text(14.5)).foregroundStyle(Theme.haze)
                    }
                    .padding(20)
                    .pageStyle()
                }
                // Stacked, so the human-check notice isn't covered by the assistant's activity.
                VStack(spacing: 8) {
                    if browser.needsHumanCheck {
                        Text(L.t("这个页面要求人机验证，请你自己在页面里完成。", "This page needs a human check. Please complete it on the page yourself."))
                            .font(Theme.text(13, .medium))
                            .foregroundStyle(Theme.page)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(Capsule().fill(Theme.ink))
                            .padding(.horizontal, 12)
                            .multilineTextAlignment(.center)
                    }
                    if let activity = browser.activity {
                        HStack(spacing: 8) {
                            StatusDot(busy: true)
                            Text(activity).font(Theme.text(13, .medium)).lineLimit(1)
                        }
                        .foregroundStyle(Theme.page)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Capsule().fill(Theme.ink))
                    }
                }
                .padding(.bottom, 12)
            }
            // The page runs under the dock, so the area around the rounded box shows the page, not a blue strip.
            .ignoresSafeArea(edges: .bottom)
            if let prompt = chat.pendingApproval {
                ApprovalCard(prompt: prompt, onAnswer: { chat.answer($0, secret: $1) })
                    .padding(12)
                    .background(Theme.page)
            }
        }
        .tabDock()
        .background(Theme.page.ignoresSafeArea())
        .onChange(of: browser.url) { _, url in
            if !editing { address = url?.absoluteString ?? "" }
        }
    }
}
