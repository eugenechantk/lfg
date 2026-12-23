import SwiftUI
import LFGCore

/// One native list bar. Features provide their own menu actions, never geometry.
struct ListHeaderToolbar<Header: View, Options: View>: ToolbarContent {
    let searchLabel: String
    let searchIdentifier: String
    var onSearch: (() -> Void)?
    @ViewBuilder var header: () -> Header
    @ViewBuilder var options: () -> Options

    @ToolbarContentBuilder var body: some ToolbarContent {
        if #available(iOS 26.0, *) {
            ToolbarItem(placement: .topBarLeading) { header() }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .topBarLeading) { header() }
        }
        if let onSearch {
            ToolbarItem(placement: .primaryAction) {
                Button(action: onSearch) {
                    BoardGlyph(kind: .search, lineWidth: 2).frame(width: 21, height: 21)
                }
                .accessibilityLabel(searchLabel)
                .accessibilityIdentifier(searchIdentifier)
            }
        }
        ToolbarItem(placement: .primaryAction) { options() }
    }
}

/// Search and More as ONE navigation bar item: the iPad sidebar's header
/// actions. As two items they could be folded into the bar's own "…" overflow
/// on a narrow sidebar: on an iPad mini Search vanished, and More became a
/// blank overflow row that opened the real menu only on a second tap
/// (2026-11-09). One item cannot be split, and its Menu opens on the first tap.
struct SidebarHeaderActions<Options: View>: View {
    let searchLabel: String
    let searchIdentifier: String
    var onSearch: (() -> Void)?
    @ViewBuilder var options: () -> Options

    var body: some View {
        HStack(spacing: 0) {
            if let onSearch {
                Button(action: onSearch) {
                    BoardGlyph(kind: .search, lineWidth: 2).frame(width: 21, height: 21)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(searchLabel)
                .accessibilityIdentifier(searchIdentifier)
            }
            options()
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .foregroundStyle(Color(.label))
        .padding(.horizontal, 2)
        .glassOrRaised(in: Capsule(), interactive: true)
    }
}

/// Insets shared by the chrome that sits inside the iPad sidebar.
enum SidebarMetrics {
    /// From the sidebar's visible edges: the floating card's where iPadOS
    /// floats it, the column's where it tiles it flat. The sidebar list is
    /// pinned to that area (`containerRelativeFrame`), so one inset reads the
    /// same in both.
    static let margin: CGFloat = 16
}

extension View {
    /// The header of a list that may be the iPad sidebar: `ListHeaderToolbar`,
    /// or in the sidebar the host status plus one `SidebarHeaderActions` item.
    func listHeaderChrome<Header: View, Options: View>(
        inSidebar: Bool, shown: Bool = true, title: String = "",
        searchLabel: String, searchIdentifier: String, onSearch: (() -> Void)?,
        @ViewBuilder header: @escaping () -> Header,
        @ViewBuilder options: @escaping () -> Options
    ) -> some View {
        self
            .toolbar(.visible, for: .navigationBar)
            .navigationTitle(shown ? "" : title)
            .toolbar {
                if shown {
                    if inSidebar {
                        SidebarHeaderToolbar(header: header) {
                            SidebarHeaderActions(searchLabel: searchLabel, searchIdentifier: searchIdentifier,
                                                 onSearch: onSearch, options: options)
                        }
                    } else {
                        ListHeaderToolbar(searchLabel: searchLabel, searchIdentifier: searchIdentifier,
                                          onSearch: onSearch, header: header, options: options)
                    }
                }
            }
    }

    /// The iPad sidebar reads as a raised surface beside the detail, so it
    /// never blends into it.
    ///
    /// Apple floats a sidebar above content (HIG, Sidebars). iPadOS 26 gives
    /// the column the elevated level when it draws the sidebar as a floating
    /// card or slides it in over the detail, and elevated `systemBackground` is
    /// #1C1C1E in dark mode. But an iPad mini on iPadOS 26.2 also tiled the
    /// column flat at the base level: pure black beside the black transcript,
    /// with no edge at all (2026-11-09). Pinning the level makes every surface
    /// in the list — its background, rows and edge fades — resolve the raised
    /// colour in every mode. Apply it to the list itself: the level is set on
    /// the controller hosting the view it is attached to.
    @ViewBuilder
    func sidebarSurface(_ enabled: Bool) -> some View {
        if enabled {
            self.background(ElevatedLevelAnchor().frame(width: 0, height: 0).accessibilityHidden(true))
        } else {
            self
        }
    }

    /// A hairline on the sidebar column's trailing edge. Light mode has no
    /// raised colour (both levels are white), so this is its edge. Where
    /// iPadOS floats the sidebar as a card, the card hides the column's outer
    /// 10pt and the line with it; it shows only on a flat column.
    func sidebarEdge(_ enabled: Bool) -> some View {
        modifier(SidebarEdge(enabled: enabled))
    }
}

private struct SidebarHeaderToolbar<Header: View, Actions: View>: ToolbarContent {
    @ViewBuilder var header: () -> Header
    @ViewBuilder var actions: () -> Actions

    var body: some ToolbarContent {
        if #available(iOS 26.0, *) {
            ToolbarItem(placement: .topBarLeading) { header() }
                .sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .topBarTrailing) { actions() }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .topBarLeading) { header() }
            ToolbarItem(placement: .topBarTrailing) { actions() }
        }
    }
}

private struct SidebarEdge: ViewModifier {
    let enabled: Bool
    @Environment(\.displayScale) private var displayScale

    func body(content: Content) -> some View {
        content.overlay(alignment: .trailing) {
            if enabled {
                Rectangle().fill(Color(.separator))
                    .frame(width: 1 / max(displayScale, 1))
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// Sets the elevated interface level on the view controller hosting the
/// sidebar list. SwiftUI has no environment value for the level, but it
/// resolves system colours with its hosting controller's traits.
private struct ElevatedLevelAnchor: UIViewRepresentable {
    func makeUIView(context: Context) -> AnchorView { AnchorView() }
    func updateUIView(_ view: AnchorView, context: Context) {}

    final class AnchorView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var responder: UIResponder? = next
            while let current = responder, !(current is UIViewController) { responder = current.next }
            // Only a column or stack root. Never the app's root controller,
            // which would raise the transcript with the list.
            // Reading an override that was never set raises an assertion, so
            // test for it with `contains` first.
            guard let controller = responder as? UIViewController,
                  controller.navigationController != nil,
                  !controller.traitOverrides.contains(UITraitUserInterfaceLevel.self) else { return }
            controller.traitOverrides.userInterfaceLevel = .elevated
        }
    }
}

struct ListOptionsLabel: View {
    let title: String
    var body: some View {
        BoardGlyph(kind: .more).frame(width: 20, height: 20)
            .foregroundStyle(Color(.label))
            .accessibilityLabel(title)
    }
}

struct ListCreateButton: View {
    let title: String
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "plus")
                .font(.system(size: 18, weight: .medium))
                .frame(width: 56, height: 56)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        // Wrap the button, not its label: the bar's glass must not eat the tap.
        .glassOrRaised(in: Circle(), interactive: true)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }
}

/// Native material and hit area match Back on both conversation screens.
struct ConversationToolbar<Heading: View>: ToolbarContent {
    let optionsTitle: String
    let optionsIdentifier: String
    var optionsEnabled = true
    let onOptions: () -> Void
    @ViewBuilder var heading: () -> Heading

    var body: some ToolbarContent {
        ToolbarItem(placement: .principal) { heading() }
        ToolbarItem(placement: .topBarTrailing) {
            Button(action: onOptions) {
                Image(uiImage: SessionOptionsGlyph.image)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .frame(width: 44, height: 44)
            .disabled(!optionsEnabled)
            .accessibilityLabel(optionsTitle)
            .accessibilityIdentifier(optionsIdentifier)
        }
    }
}

/// Sessions and durable chats share the complete native header, including
/// title disclosure and navigation transitions, rather than only its label.
struct ConversationNavigationHeader: ViewModifier {
    let title: String
    let fullTitle: String
    let status: SessionStatusLine.State
    let queued: Int
    let hostLabel: String?
    let project: String?
    @Binding var showingFullTitle: Bool
    let optionsTitle: String
    let optionsIdentifier: String
    var optionsEnabled = true
    var titleIdentifier = "sessionTitle"
    var statusIdentifier = "sessionStatusLine"
    var disclosureIdentifier = "fullTitleCard"
    var titleHint = "Shows the full session title"
    let onOptions: () -> Void

    func body(content: Content) -> some View {
        content
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ConversationToolbar(optionsTitle: optionsTitle, optionsIdentifier: optionsIdentifier,
                    optionsEnabled: optionsEnabled, onOptions: onOptions) {
                    SessionTitleBarContent(title: title, status: status, queued: queued,
                        hostLabel: hostLabel, project: project, titleIdentifier: titleIdentifier,
                        statusIdentifier: statusIdentifier, titleHint: titleHint) {
                        withAnimation(.easeOut(duration: 0.18)) { showingFullTitle.toggle() }
                    }
                }
            }
            .overlay(alignment: .top) {
                if showingFullTitle {
                    ConversationTitleCard(title: fullTitle) {
                        withAnimation(.easeOut(duration: 0.18)) { showingFullTitle = false }
                    }.accessibilityIdentifier(disclosureIdentifier)
                }
            }
    }
}

private struct ConversationTitleCard: View {
    let title: String
    let onClose: () -> Void

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .multilineTextAlignment(.leading)
            .lineLimit(12)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(.separator), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
            .contentShape(Rectangle())
            .onTapGesture(perform: onClose)
    }
}

/// The same header moves into the transcript when the iPad reader is docked.
struct ConversationPaneHeader<Heading: View>: View {
    let listTitle: String
    let listIdentifier: String
    var needsInputCount = 0
    let optionsTitle: String
    let optionsIdentifier: String
    let onShowList: () -> Void
    let onOptions: () -> Void
    @ViewBuilder var heading: () -> Heading

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onShowList) {
                Image(systemName: "sidebar.leading").frame(width: 44, height: 44)
            }
            .buttonStyle(.plain).glassOrRaised(in: Circle(), interactive: true)
            .overlay(alignment: .topTrailing) {
                if needsInputCount > 0 {
                    Text("\(needsInputCount)").font(.caption2.bold())
                        .padding(4).background(.orange, in: Circle())
                }
            }
            .accessibilityLabel(listTitle).accessibilityIdentifier(listIdentifier)
            heading().frame(maxWidth: .infinity)
            Button(action: onOptions) {
                Image(uiImage: SessionOptionsGlyph.image).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain).glassOrRaised(in: Circle(), interactive: true)
            .accessibilityLabel(optionsTitle).accessibilityIdentifier(optionsIdentifier)
        }.padding(.horizontal, 10)
    }
}

struct SidebarToggleToolbar: ToolbarContent {
    @Binding var visibility: NavigationSplitViewVisibility
    let title: String
    let identifier: String

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                withAnimation(.easeInOut(duration: 0.22)) {
                    visibility = visibility == .detailOnly ? .doubleColumn : .detailOnly
                }
            } label: { Image(systemName: "sidebar.leading") }
            .keyboardShortcut("s", modifiers: [.command, .control])
            .accessibilityIdentifier(identifier)
            .accessibilityLabel(visibility == .detailOnly ? "Show \(title)" : "Hide \(title)")
            .help(visibility == .detailOnly ? "Show \(title)" : "Hide \(title)")
        }
    }
}

struct ConversationHeaderFade: View {
    let height: CGFloat
    var body: some View {
        ChromeFade(edge: .top, barHeight: height).offset(y: -height)
    }
}

extension View {
    /// The fade needs transcript content beneath the navigation bar. Keep its
    /// viewport treatment shared as well as its title and toolbar controls.
    @ViewBuilder
    func conversationHeaderScrollChrome(height: CGFloat) -> some View {
        if #available(iOS 26.0, *) {
            self
                .ignoresSafeArea(.container, edges: .top)
                .scrollEdgeEffectHidden(true, for: [.top, .bottom])
                .overlay(alignment: .top) { ConversationHeaderFade(height: height) }
        } else {
            self
                .ignoresSafeArea(.container, edges: .top)
                .overlay(alignment: .top) { ConversationHeaderFade(height: height) }
        }
    }
}

struct ConversationComposerFade: View {
    let bottomSafeAreaInset: CGFloat
    var body: some View {
        GeometryReader { proxy in
            ChromeFade(edge: .bottom, barHeight: proxy.size.height + bottomSafeAreaInset)
                .offset(y: -ChromeFade.tail(.bottom))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct ComposerModelLabel: View {
    let text: String
    var body: some View {
        HStack(spacing: 5) {
            Text(text).lineLimit(1)
            BoardGlyph(kind: .chevronDown, lineWidth: 3).frame(width: 9, height: 9)
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(S2.chipInk)
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(S2.chip, in: Capsule())
        .contentShape(Capsule())
    }
}
