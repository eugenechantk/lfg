from pathlib import Path
p=Path('shared/Message/ChatSessionsView.swift');s=p.read_text();a=s.index('struct ChatSessionScreen:');b=s.index('private enum ChatSettingsPage:',a);part=s[a:b]
part=part.replace('    private var paneCanvas:', '''    private var isDesktop: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }
    private var paneCanvas:''')
part=part.replace('''        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        .navigationTitle''','''        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        #if os(macOS)
        .safeAreaInset(edge: .top, spacing: 0) { macThreadHeader }
        #endif
        .navigationTitle''')
part=part.replace('''        #endif
        .toolbar {
            ToolbarItem(placement: headingPlacement)''','''        #endif
        #if os(iOS)
        .toolbar {
            ToolbarItem(placement: headingPlacement)''',1)
part=part.replace('''        .sheet(isPresented: $showingSettings)''','''        #endif
        .sheet(isPresented: $showingSettings)''',1)
a=part.index('    private var threadHeading:')
part=part[:a]+'''    #if os(macOS)
    private var macThreadHeader: some View {
        HStack(spacing: 9) {
            Button { showingSettings = true } label: {
                HStack(spacing: 9) {
                    ChatAvatar(name: record?.name ?? "Chat", size: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(record?.name ?? "Chat").font(.system(size: 13, weight: .semibold)).foregroundStyle(ChatColors.ink)
                        Text("\\(record?.statusLabel ?? "Connecting…") · \\(host.name)")
                            .font(.system(size: 11)).foregroundStyle(ChatColors.secondary)
                    }
                }
            }.buttonStyle(.plain).disabled(record == nil).accessibilityLabel("Chat details").accessibilityIdentifier("chat_details")
            Spacer(minLength: 4)
            Button { showingSettings = true } label: {
                Image(systemName: "slider.horizontal.3").font(.system(size: 16)).foregroundStyle(ChatColors.secondary).frame(width: 28, height: 28)
            }.buttonStyle(.plain).disabled(record == nil).accessibilityLabel("Chat settings").accessibilityIdentifier("chat_settings")
        }.padding(.horizontal, 14).frame(height: 44).background(ChatColors.canvas)
            .overlay(alignment: .bottom) { Rectangle().fill(ChatColors.separator).frame(height: 1) }
    }
    #endif
''' +part[a:]
part=part.replace('VStack(alignment: .leading, spacing: 18) {\n            TextField', 'VStack(alignment: .leading, spacing: isDesktop ? 10 : 18) {\n            TextField')
part=part.replace('.font(.system(size: 17)).frame(minHeight: 22).disabled(pendingSend', '.font(.system(size: isDesktop ? 13 : 17)).frame(minHeight: isDesktop ? 18 : 22).disabled(pendingSend')
part=part.replace('size: 13, weight: .medium)).foregroundStyle(ChatColors.hex(0xD1D1D6))', 'size: isDesktop ? 11 : 13, weight: .medium)).foregroundStyle(ChatColors.hex(0xD1D1D6))')
part=part.replace('.padding(.horizontal, 10).frame(height: 28)', '.padding(.horizontal, isDesktop ? 8 : 10).frame(height: isDesktop ? 24 : 28)')
part=part.replace('.frame(width: 34, height: 34)', '.frame(width: isDesktop ? 28 : 34, height: isDesktop ? 28 : 34)')
part=part.replace('size: 17, weight: .bold', 'size: isDesktop ? 14 : 17, weight: .bold')
part=part.replace('.padding(.top, 11).padding(.bottom, 10).frame(minHeight: 96)', '.padding(.top, isDesktop ? 9 : 11).padding(.bottom, isDesktop ? 8 : 10).frame(minHeight: isDesktop ? 80 : 96)')
part=part.replace('RoundedRectangle(cornerRadius: 24)', 'RoundedRectangle(cornerRadius: isDesktop ? 18 : 24)')
part=part.replace('LazyVStack(alignment: .leading, spacing: 14)', 'LazyVStack(alignment: .leading, spacing: isDesktop ? 11 : 14)')
part=part.replace('Text(message.text).font(.system(size: 17)).lineSpacing(2)', 'Text(message.text).font(.system(size: isDesktop ? 13 : 17)).lineSpacing(isDesktop ? 1 : 2)')
part=part.replace('.padding(.horizontal, 14).padding(.vertical, 10)', '.padding(.horizontal, isDesktop ? 11 : 14).padding(.vertical, isDesktop ? 7 : 10)')
part=part.replace('RoundedRectangle(cornerRadius: 20)', 'RoundedRectangle(cornerRadius: isDesktop ? 14 : 20)')
part=part.replace('assistantText(message.text).foregroundStyle(ChatColors.ink).lineSpacing(4)', 'assistantText(message.text).foregroundStyle(ChatColors.ink).lineSpacing(isDesktop ? 2 : 4)')
part=part.replace('FontSize(17)', 'FontSize(isDesktop ? 13 : 17)').replace('Text(.init(text)).font(.system(size: 17))', 'Text(.init(text)).font(.system(size: isDesktop ? 13 : 17))')
s=s[:s.index('struct ChatSessionScreen:')]+part+s[b:];p.write_text(s)
