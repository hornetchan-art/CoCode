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

private let tabOnlyDockHeight: CGFloat = 80

extension View {
    /// The bottom dock with only the tab row.
    func tabDock() -> some View {
        tabDock { EmptyView() }
    }

    /// The browser's tab-only dock overlays the page instead of reserving an opaque-looking strip.
    /// Its transparent margins therefore reveal the web page around the rounded box.
    func browserTabDock() -> some View {
        tabDock(spacing: -tabOnlyDockHeight, above: { EmptyView() }, composer: { EmptyView() })
    }

    /// The bottom dock: `composer` on top, the tab row under it, both in one rounded box.
    func tabDock<Composer: View>(@ViewBuilder composer: () -> Composer) -> some View {
        tabDock(above: { EmptyView() }, composer: composer)
    }

    /// The bottom dock with `above` drawn outside the box, just over its top edge.
    func tabDock<Above: View, Composer: View>(spacing: CGFloat = 0,
                                              @ViewBuilder above: () -> Above,
                                              @ViewBuilder composer: () -> Composer) -> some View
    {
        // Hidden here rather than once in RootView so pushed screens (task detail) hide it too.
        toolbar(.hidden, for: .tabBar)
            .safeAreaInset(edge: .bottom, spacing: spacing) {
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

    /// Space between the box's edge and everything inside it, on all four sides.
    private let inset: CGFloat = 10
    private let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)

    var body: some View {
        VStack(spacing: 6) {
            above.padding(.horizontal, 12 + inset)
            box
        }
        .padding(.top, 6)
    }

    private var box: some View {
        VStack(spacing: 8) {
            composer
            HStack(spacing: 4) {
                ForEach(items) { item in tabButton(item) }
            }
        }
        .padding(inset)
        // Live frosted glass over the page, with a dark tint for contrast.
        .background {
            shape.fill(.ultraThinMaterial)
                .overlay(shape.fill(Theme.deep.opacity(0.5)))
        }
        .overlay(shape.strokeBorder(Theme.faint, lineWidth: 1))
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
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
            .frame(height: 48)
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
