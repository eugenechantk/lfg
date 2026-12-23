from pathlib import Path
p=Path('shared/Message/ChatSessionsView.swift');s=p.read_text()
s=s.replace('    @State private var selectedChat: ChatLocation?','    @State private var selectedChat: ChatLocation?\n    #if os(macOS)\n    @State private var availableWidth: CGFloat = 1000\n    #endif')
s=s.replace('''        #if os(macOS)
        true
        #else
        horizontalSizeClass == .regular''','''        #if os(macOS)
        availableWidth >= 700
        #else
        horizontalSizeClass == .regular''',1)
s=s.replace('''            if usesSplit {
                NavigationSplitView {''','''            if usesSplit {
                #if os(iOS)
                tabletLayout
                #else
                NavigationSplitView {''',1)
s=s.replace('chatList.navigationSplitViewColumnWidth(min: 320, ideal: 320, max: 320)', 'chatList.navigationSplitViewColumnWidth(min: 300, ideal: 300, max: 300)')
s=s.replace('''                }.navigationSplitViewStyle(.balanced)
            } else {''','''                }.navigationSplitViewStyle(.balanced)
                #endif
            } else {''',1)
s=s.replace('''        .preferredColorScheme(.dark)
        .sheet(isPresented: $showCreate)''','''        .preferredColorScheme(.dark)
        #if os(macOS)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .onChange(of: usesSplit) { _, split in
            if split, let current = path.last { selectedChat = current; path = [] }
            else if !split, let selectedChat, path.isEmpty { path = [selectedChat] }
        }
        #endif
        .sheet(isPresented: $showCreate)''',1)
a=s.index('    private func open(_ item: ChatLocation)');s=s[:a]+'''    private var isTablet: Bool {
        #if os(iOS)
        usesSplit
        #else
        false
        #endif
    }
    private var listCanvas: Color { isTablet ? ChatColors.raised : ChatColors.canvas }
    #if os(iOS)
    private var tabletLayout: some View {
        HStack(spacing: 18) {
            chatList.frame(width: 320)
                .clipShape(RoundedRectangle(cornerRadius: 26))
            NavigationStack {
                Group {
                    if let selectedChat {
                        ChatSessionScreen(host: selectedChat.host, sessionID: selectedChat.session.id, onRead: onRead).id(selectedChat.id)
                    } else {
                        ContentUnavailableView("Choose a chat", systemImage: "bubble.left.and.bubble.right",
                            description: Text("Your conversations keep their own instructions and memory."))
                            .frame(maxWidth: .infinity, maxHeight: .infinity).background(ChatColors.raised)
                    }
                }
            }.clipShape(RoundedRectangle(cornerRadius: 26))
        }.padding(.horizontal, 10).padding(.top, 18).padding(.bottom, 10).background(ChatColors.canvas)
    }
    #endif
''' + s[a:]
# Only the list surface uses its pane color; leave phone thread colors intact.
a=s.index('    private var chatList:');b=s.index('    private var listHeader:',a)
part=s[a:b]
start=part.index('                    VStack(spacing: 12) {');end=part.index('                }\n                ForEach(chats.filter',start)
part=part[:start]+'''                    emptyList
''' +part[end:]
part=part.replace('.background(ChatColors.canvas)', '.background(listCanvas)')
s=s[:a]+part+s[b:]
s=s.replace('    private var listHeader: some View {','''    private var emptyList: some View {
        VStack(spacing: 13) {
            HStack(spacing: -8) {
                ChatAvatar(name: "Mail", size: 54).rotationEffect(.degrees(-8))
                ChatAvatar(name: "Scout", size: 56).zIndex(2)
                ChatAvatar(name: "Patch", size: 54).rotationEffect(.degrees(8))
            }.padding(.bottom, 8)
            Text("No chats yet").font(.system(size: 22, weight: .semibold))
            Text("Give a chat a name and standing instructions. It keeps one lasting conversation and what it learns from then on.")
                .font(.system(size: 16)).lineSpacing(3).foregroundStyle(ChatColors.hex(0xD1D1D6))
            Button { showCreate = true } label: {
                Label("New chat", systemImage: "plus").font(.system(size: 17, weight: .semibold))
                    .padding(.horizontal, 22).frame(height: 50)
                    .background(ChatColors.hex(0x0A6EE0), in: Capsule()).foregroundStyle(.white)
            }.buttonStyle(.plain).padding(.top, 6).disabled(hosts.isEmpty)
                .accessibilityIdentifier("chat_empty_create")
            Text(hosts.isEmpty ? "Connect a host to start a conversation." : "Instructions and memory are private to each chat.")
                .font(.system(size: 13)).lineSpacing(3).foregroundStyle(ChatColors.muted)
        }.multilineTextAlignment(.center).padding(.horizontal, 32).frame(maxWidth: .infinity)
            .containerRelativeFrame(.vertical) { height, _ in max(420, height - 100) }
            .accessibilityElement(children: .contain).accessibilityIdentifier("chat_empty")
    }
    @ViewBuilder private var listHeader: some View {
        #if os(macOS)
        macHeader
        #else
        if isTablet { tabletHeader } else { phoneHeader }
        #endif
    }
    #if os(macOS)
    private var macHeader: some View {
        HStack(spacing: 8) {
            hostStrip
            Spacer(minLength: 0)
            Menu {
                Text("Most recent activity first")
                Divider()
                Button("New chat") { showCreate = true }.disabled(hosts.isEmpty).keyboardShortcut("n")
                Button("Mark all read") { for id in unreadIDs { onRead?(id) } }.disabled(unreadIDs.isEmpty)
                Button("Refresh") { Task { await refresh() } }
            } label: {
                HStack(spacing: 4) { Text("Most recent"); Image(systemName: "chevron.up.chevron.down").font(.system(size: 8)) }
                    .font(.system(size: 12)).foregroundStyle(ChatColors.secondary)
            }.menuStyle(.borderlessButton).fixedSize().accessibilityIdentifier("chat_options")
        }.padding(.horizontal, 16).padding(.vertical, 8).background(listCanvas)
            .overlay(alignment: .bottom) { Rectangle().fill(.white.opacity(0.06)).frame(height: 1) }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { showingSearch.toggle(); if !showingSearch { query = "" } } label: { Label("Search chats", systemImage: "magnifyingglass") }
                        .accessibilityIdentifier("chat_search")
                }
            }
    }
    #else
    private var tabletHeader: some View {
        HStack(spacing: 0) {
            HStack(spacing: 7) {
                Circle().fill(offlineHosts.isEmpty ? ChatColors.green : ChatColors.amber).frame(width: 8, height: 8)
                Text("\\(hosts.count) \\(hosts.count == 1 ? "host" : "hosts")").font(.system(size: 16, weight: .semibold))
            }.accessibilityIdentifier("chat_hosts")
            Spacer(minLength: 0)
            Button { showingSearch.toggle(); if !showingSearch { query = "" } } label: {
                Image(systemName: "magnifyingglass").font(.system(size: 21)).frame(width: 44, height: 44)
            }.accessibilityLabel("Search chats").accessibilityIdentifier("chat_search")
            Menu {
                Button("New chat") { showCreate = true }.disabled(hosts.isEmpty)
                Button("Mark all read") { for id in unreadIDs { onRead?(id) } }.disabled(unreadIDs.isEmpty)
                Button("Refresh") { Task { await refresh() } }
            } label: {
                Image(systemName: "plus").font(.system(size: 21)).frame(width: 44, height: 44)
            }.accessibilityLabel("Chat options").accessibilityIdentifier("chat_options")
        }.buttonStyle(.plain).foregroundStyle(.white)
            .padding(.leading, 16).padding(.trailing, 4).frame(height: 56).padding(.bottom, 10).background(listCanvas)
    }
    #endif
    private var phoneHeader: some View {''',1)
# Row scales with the platform, without changing phone layout.
a=s.index('    private func chatRow(');b=s.index('    private func startPolling()',a);part=s[a:b]
part=part.replace('''        let unread = unreadIDs.contains(chat.id)
        return HStack(alignment: .top, spacing: 12) {''','''        let unread = unreadIDs.contains(chat.id)
        #if os(macOS)
        let avatar: CGFloat = 30, gap: CGFloat = 10, title: CGFloat = 14, time: CGFloat = 11
        let status: CGFloat = 12, purpose: CGFloat = 11, top: CGFloat = 9, bottom: CGFloat = 10
        let firstHeight: CGFloat = 19, secondHeight: CGFloat = 16, thirdHeight: CGFloat = 15
        let avatarTop: CGFloat = 11, leading: CGFloat = 16, trailing: CGFloat = 14, badge: CGFloat = 9, ring: CGFloat = 2
        let inlineStatus = false
        #else
        let avatar: CGFloat = isTablet ? 34 : 38, gap: CGFloat = isTablet ? 11 : 12, title: CGFloat = 17, time: CGFloat = 13
        let status: CGFloat = 15, purpose: CGFloat = 13, top: CGFloat = 11, bottom: CGFloat = 12
        let firstHeight: CGFloat = 22, secondHeight: CGFloat = 20, thirdHeight: CGFloat = 18
        let avatarTop: CGFloat = isTablet ? 12 : 13, leading: CGFloat = isTablet ? 12 : 20, trailing: CGFloat = isTablet ? 8 : 16
        let badge: CGFloat = isTablet ? 10 : 11, ring: CGFloat = 2.5
        let inlineStatus = true
        #endif
        return HStack(alignment: .top, spacing: gap) {''')
part=part.replace('ChatAvatar(name: chat.name, size: 38, state: chat.state, unread: unread, offline: offline)\n                .padding(.top, 13)', 'ChatAvatar(name: chat.name, size: avatar, state: chat.state, unread: unread, offline: offline, badgeSize: badge, ringWidth: ring, backdrop: listCanvas, halo: inlineStatus)\n                .padding(.top, avatarTop)')
part=part.replace('size: 17, weight: unread || chat.state == "blocked" ? .semibold : .regular', 'size: title, weight: unread || chat.state == "blocked" ? (inlineStatus ? .semibold : .bold) : (inlineStatus ? .regular : .semibold)').replace('size: 13)).foregroundStyle(ChatColors.muted).lineLimit(1)', 'size: time)).foregroundStyle(ChatColors.muted).lineLimit(1)',1)
part=part.replace('.frame(minHeight: 22)', '.frame(minHeight: firstHeight)').replace('chat.state == "working" && !offline {','chat.state == "working" && !offline && inlineStatus {').replace('chat.state == "blocked" && !offline {','chat.state == "blocked" && !offline && inlineStatus {')
part=part.replace('font(.system(size: 15)).lineLimit(1)', 'font(.system(size: status)).lineLimit(1)').replace('.frame(minHeight: 20,', '.frame(minHeight: secondHeight,')
part=part.replace('font(.system(size: 13)).foregroundStyle(ChatColors.muted)', 'font(.system(size: purpose)).foregroundStyle(ChatColors.muted)').replace('.frame(minHeight: 18,', '.frame(minHeight: thirdHeight,')
part=part.replace('.padding(.top, 11).padding(.bottom, 12)', '.padding(.top, top).padding(.bottom, bottom)')
part=part.replace('.frame(height: 0.5)', '.frame(height: inlineStatus ? 0.5 : 1)')
part=part.replace('chat.state == "working" ? ChatColors.green : chat.state == "blocked" ? ChatColors.amber : ChatColors.secondary', 'chat.state == "working" ? (inlineStatus ? ChatColors.green : ChatColors.secondary) : chat.state == "blocked" ? (inlineStatus ? ChatColors.amber : ChatColors.hex(0xFFB340)) : ChatColors.secondary')
part=part.replace('''        }.padding(.leading, 20).padding(.trailing, 16)
            .background(selectedChat?.id == item.id && usesSplit ? ChatColors.selection : .clear)''','''        }.padding(.leading, leading).padding(.trailing, trailing)
            .background(selectedChat?.id == item.id && usesSplit ? ChatColors.selection : .clear, in: RoundedRectangle(cornerRadius: isTablet ? 12 : 0))
            .padding(.horizontal, isTablet ? 8 : 0)''')
s=s[:a]+part+s[b:]
# Card-style thread on iPad, with native toolbar controls inside the card.
s=s.replace('''    @State private var model = ChatSessionModel()
    private var record:''','''    @State private var model = ChatSessionModel()
    #if os(iOS)
    @Environment(\\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    private var isTablet: Bool {
        #if os(iOS)
        horizontalSizeClass == .regular
        #else
        false
        #endif
    }
    private var paneCanvas: Color { isTablet ? ChatColors.raised : ChatColors.canvas }
    private var headingPlacement: ToolbarItemPlacement {
        #if os(iOS)
        isTablet ? .topBarLeading : .principal
        #else
        .principal
        #endif
    }
    private var record:''',1)
a=s.index('            ToolbarItem(placement: .principal) {',s.index('struct ChatSessionScreen:'))
b=s.index('            ToolbarItem(placement: .primaryAction)',a)
s=s[:a]+'''            ToolbarItem(placement: headingPlacement) { threadHeading }
''' +s[b:]
a=s.index('    private var composer:',s.index('struct ChatSessionScreen:'))
s=s[:a]+'''    private var threadHeading: some View {
        Button { showingSettings = true } label: {
            HStack(spacing: 11) {
                if isTablet { ChatAvatar(name: record?.name ?? "Chat", size: 34) }
                VStack(alignment: isTablet ? .leading : .center, spacing: 3) {
                    Text(record?.name ?? "Chat").font(.system(size: 17, weight: .semibold)).lineLimit(1)
                    HStack(spacing: 5) {
                        Circle().fill(ChatColors.status(record?.state ?? "idle")).frame(width: 7, height: 7)
                            .background(Circle().fill(record?.state == "working" ? ChatColors.green.opacity(0.25) : .clear).padding(-3))
                        Text(record?.statusLabel ?? "Connecting…")
                            .foregroundStyle(record?.state == "working" ? ChatColors.green : record?.state == "blocked" ? ChatColors.amber : ChatColors.secondary)
                        Text("· \\(host.name)").foregroundStyle(ChatColors.secondary)
                    }.font(.system(size: 12)).accessibilityIdentifier("chat_status")
                }
            }
        }.buttonStyle(.plain).foregroundStyle(.white).disabled(record == nil)
            .accessibilityLabel("Chat details").accessibilityIdentifier("chat_details")
    }
''' +s[a:]
a=s.index('struct ChatSessionScreen:');b=s.index('private enum ChatSettingsPage:',a);part=s[a:b]
part=part.replace('.background(ChatColors.canvas)\n        .preferredColorScheme', '.background(paneCanvas)\n        .preferredColorScheme')
part=part.replace('.background(ChatColors.raised, in: RoundedRectangle(cornerRadius: 24))', '.background(isTablet ? ChatColors.canvas : ChatColors.raised, in: RoundedRectangle(cornerRadius: 24))')
part=part.replace('.background(ChatColors.canvas.opacity(0.95))', '.background(paneCanvas.opacity(0.95))')
s=s[:a]+part+s[b:]
# The same monogram component uses each pane's surrounding surface.
s=s.replace('''    var offline = false
    var body: some View {''','''    var offline = false
    var badgeSize: CGFloat = 11
    var ringWidth: CGFloat = 2.5
    var backdrop: Color = ChatColors.canvas
    var halo = true
    var body: some View {''')
s=s.replace('Circle().fill(offline ? ChatColors.canvas : unread', 'Circle().fill(offline ? backdrop : unread')
s=s.replace('.frame(width: 11, height: 11).padding(2.5)\n                        .background(ChatColors.canvas, in: Circle())', '.frame(width: badgeSize, height: badgeSize).padding(ringWidth)\n                        .background(backdrop, in: Circle())')
s=s.replace('!offline && state != \"idle\" ?', 'halo && !offline && state != \"idle\" ?')
s=s.replace('    static let separator = hex(0x2C2C2E)', '    static var separator: Color {\n        #if os(macOS)\n        .white.opacity(0.06)\n        #else\n        hex(0x2C2C2E)\n        #endif\n    }')
s=s.replace('    static let secondary = hex(0xA1A1A6)', '    static var secondary: Color {\n        #if os(macOS)\n        hex(0xA8A8B0)\n        #else\n        hex(0xA1A1A6)\n        #endif\n    }')
s=s.replace('    static let muted = hex(0x8E8E93)', '    static var muted: Color {\n        #if os(macOS)\n        hex(0x8A8A93)\n        #else\n        hex(0x8E8E93)\n        #endif\n    }')
s=s.replace('    static let canvas = Color.black', '''    static var canvas: Color {
        #if os(macOS)
        hex(0x1B1B1E)
        #else
        .black
        #endif
    }''')
p.write_text(s)
