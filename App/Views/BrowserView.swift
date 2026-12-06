import SwiftUI

/// The in-app browser. Same page the chat assistant reads and clicks.
struct BrowserView: View {
    @EnvironmentObject private var browser: BrowserController
    @EnvironmentObject private var chat: ChatEngine
    @State private var address = ""
    @FocusState private var editing: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { browser.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!browser.canGoBack)
                TextField(L.t("网址或搜索", "URL or search"), text: $address)
                    .keyboardType(.webSearch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($editing)
                    .onSubmit { browser.open(address) }
                    .fieldStyle()
                Button { browser.reload() } label: {
                    Image(systemName: browser.isLoading ? "xmark" : "arrow.clockwise")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Theme.deep)

            ZStack(alignment: .bottom) {
                WebViewHost(controller: browser)
                if browser.url == nil {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(L.t("浏览器", "Browser")).font(Theme.display(34))
                        Text(L.t("你可以自己浏览，也可以在“对话”里让我操作这个页面。需要登录的网站，在这里登录一次就会记住。密码和支付信息请你自己填。",
                                 "Browse here yourself, or ask in Chat and I'll work on this page. Sign in to sites here once and they stay signed in. Type passwords and payment details yourself."))
                            .font(Theme.text(14.5)).foregroundStyle(Theme.haze)
                    }
                    .padding(20)
                    .pageStyle()
                }
                if let activity = browser.activity {
                    HStack(spacing: 8) {
                        StatusDot(busy: true)
                        Text(activity).font(Theme.text(13, .medium)).lineLimit(1)
                    }
                    .foregroundStyle(Theme.page)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(Theme.ink))
                    .padding(.bottom, 12)
                }
            }
            if let prompt = chat.pendingApproval {
                ApprovalCard(prompt: prompt, onAnswer: { chat.answer($0, secret: $1) })
                    .padding(12)
                    .background(Theme.page)
            }
        }
        .background(Theme.page.ignoresSafeArea())
        .onChange(of: browser.url) { _, url in
            if !editing { address = url?.absoluteString ?? "" }
        }
    }
}
