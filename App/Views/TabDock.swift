import SwiftUI

/// Which page is showing. RootView owns it; screens read it through the environment.
private struct TabSelectionKey: EnvironmentKey {
    static let defaultValue = Binding.constant(RootView.Tab.chat)
}

extension EnvironmentValues {
    var tabSelection: Binding<RootView.Tab> {
        get { self[TabSelectionKey.self] }
        set { self[TabSelectionKey.self] = newValue }
    }
}

extension View {
    /// Shows a page when it's the selected tab and keeps it out of hit testing and VoiceOver otherwise.
    func page(_ visible: Bool) -> some View {
        opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
    }

    /// The bottom dock with only the tab row.
    func tabDock() -> some View {
        tabDock { EmptyView() }
    }

    /// The bottom dock: `composer` on top, the tab row under it, both in one rounded box.
    func tabDock<Composer: View>(@ViewBuilder composer: () -> Composer) -> some View {
        tabDock(above: { EmptyView() }, composer: composer)
    }

    /// The bottom dock with `above` drawn outside the box, just over its top edge.
    func tabDock<Above: View, Composer: View>(@ViewBuilder above: () -> Above,
                                              @ViewBuilder composer: () -> Composer) -> some View
    {
        safeAreaInset(edge: .bottom, spacing: 0) {
            TabDock(above: above(), composer: composer())
        }
    }
}

/// The tab row, drawn inside the same rounded box as the screen's composer.
struct TabDock<Above: View, Composer: View>: View {
    @Environment(\.tabSelection) private var selection
    @EnvironmentObject private var tasks: TaskCenter
    let above: Above
    let composer: Composer

    private struct Item: Identifiable {
        let tab: RootView.Tab
        let title: String
        let icon: String
        var id: RootView.Tab { tab }
    }

    private var items: [Item] {
        [
            Item(tab: .chat, title: L.t("对话", "Chat"), icon: "bubble.left.and.bubble.right"),
            Item(tab: .tasks, title: L.t("任务", "Tasks"), icon: "terminal"),
            Item(tab: .browser, title: L.t("浏览器", "Browser"), icon: "safari"),
            Item(tab: .settings, title: L.t("设置", "Settings"), icon: "gearshape"),
        ]
    }

    private let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)

    var body: some View {
        VStack(spacing: 4) {
            above.padding(.horizontal, 24)
            box
        }
    }

    private var box: some View {
        VStack(spacing: 0) {
            composer
            HStack(spacing: 4) {
                ForEach(items) { item in tabButton(item) }
            }
            .padding(.top, 4)
            .padding(.bottom, 2)
        }
        .padding(.horizontal, 8)
        .padding(.top, 6)
        .background(shape.fill(Theme.deep))
        .overlay(shape.strokeBorder(Theme.faint, lineWidth: 1))
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
    }

    private func tabButton(_ item: Item) -> some View {
        let selected = selection.wrappedValue == item.tab
        // Waiting tasks show on the Tasks tab only while another page is open.
        let badge = item.tab == .tasks && !selected ? tasks.waitingCount : 0
        return Button {
            selection.wrappedValue = item.tab
        } label: {
            VStack(spacing: 3) {
                Image(systemName: item.icon).font(.system(size: 18, weight: .medium))
                Text(item.title).font(Theme.text(11))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background(Capsule().fill(selected ? Theme.ink.opacity(0.14) : Color.clear))
            .overlay(alignment: .topTrailing) {
                if badge > 0 {
                    Text("\(badge)")
                        .font(Theme.text(10, .semibold))
                        .foregroundStyle(Theme.page)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(Theme.yellow))
                        .offset(x: -10, y: 2)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(selected ? Theme.ink : Theme.haze)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
