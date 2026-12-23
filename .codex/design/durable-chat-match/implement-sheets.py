from pathlib import Path
p=Path('shared/Message/ChatSessionsView.swift');s=p.read_text();a=s.index('private struct ChatCreateSheet: View {');b=s.index('// Own network work',a)
s=s[:a]+'''private struct ChatCreateSheet: View {
    let hosts: [ScheduledTaskHost]
    let created: (ScheduledTaskHost, ChatSessionRecord) -> Void
    @State private var hostID = ""
    private var host: ScheduledTaskHost? { hosts.first { $0.id == hostID } ?? hosts.first }
    @State private var name = ""
    @State private var instructions = ""
    @State private var memory = ""
    @State private var model = ""
    @State private var busy = false
    @State private var error: String?
    @Environment(\\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        ChatAvatar(name: name.isEmpty ? "Chat" : name, size: 52)
                        TextField("Name your chat", text: $name).textFieldStyle(.plain)
                            .font(.system(size: 20, weight: .semibold)).padding(.horizontal, 14).frame(height: 48)
                            .background(ChatColors.field, in: RoundedRectangle(cornerRadius: 14))
                            .accessibilityLabel("Chat name").accessibilityIdentifier("chat_name")
                    }.padding(.horizontal, 2)
                    ChatPrivateEditor(title: "Instructions", text: $instructions, identifier: "chat_instructions",
                        hint: "How should this chat respond?", helper: "This is the chat’s personality. It stays with this thread and is not shared with your other chats.")
                    VStack(alignment: .leading, spacing: 8) {
                        ChatSectionHeading(title: "Model")
                        ChatModelPicker(selection: $model).accessibilityIdentifier("chat_create_model")
                        Text("Claude Code replies on \\(host?.name ?? "your host").")
                            .font(.system(size: 13)).foregroundStyle(ChatColors.muted).padding(.horizontal, 2)
                    }
                    ChatPrivateEditor(title: "Memory", text: $memory, identifier: "chat_memory",
                        hint: "Facts and preferences to remember", helper: "Private to this chat. You can read and change it at any time.", height: 94)
                    if hosts.count > 1 {
                        VStack(alignment: .leading, spacing: 8) {
                            ChatSectionHeading(title: "Host")
                            Picker("Replies run on", selection: $hostID) {
                                ForEach(hosts) { Text($0.name).tag($0.id) }
                            }.padding(12).background(ChatColors.field, in: RoundedRectangle(cornerRadius: 14))
                                .accessibilityIdentifier("chat_host_picker")
                        }
                    }
                    if hosts.isEmpty { Text("Connect a host to create a chat.").font(.callout).foregroundStyle(ChatColors.amber) }
                    if let error { Text(error).font(.callout).foregroundStyle(ChatColors.amber).accessibilityIdentifier("chat_create_error") }
                }.padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 16).disabled(busy)
            }.scrollDismissesKeyboard(.interactively)
                .background(ChatColors.raised)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    Button { Task { await create() } } label: {
                        HStack(spacing: 8) {
                            if busy { ProgressView().tint(.white) }
                            Text(busy ? "Creating chat…" : "Create chat").font(.system(size: 17, weight: .semibold))
                        }.foregroundStyle(.white).frame(maxWidth: .infinity).frame(height: 50)
                            .background(ChatColors.hex(0x0A6EE0), in: Capsule())
                    }.buttonStyle(.plain)
                        .disabled(busy || host == nil || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .opacity(!busy && host != nil && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 1 : 0.45)
                        .accessibilityIdentifier("chat_create_save")
                        .padding(.horizontal, 16).padding(.vertical, 12).background(ChatColors.raised)
                }
                .navigationTitle("New chat")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }.disabled(busy).accessibilityIdentifier("chat_create_cancel")
                    }
                }
        }
        .tint(ChatColors.hex(0x409CFF)).preferredColorScheme(.dark)
        .interactiveDismissDisabled(busy)
        .presentationBackground(ChatColors.raised)
        .presentationCornerRadius(34).presentationDragIndicator(.visible)
        .onAppear { if hostID.isEmpty { hostID = hosts.first?.id ?? "" } }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 680)
        #endif
    }
    private func create() async {
        guard let host else { return }
        busy = true; error = nil; defer { busy = false }
        do { created(host, try await ChatSessionsClient(host: host).create(name: name, instructions: instructions, memory: memory, model: model)) }
        catch { self.error = error.localizedDescription }
    }
}

''' + s[b:]
a=s.index('private struct ChatSettingsSheet: View {');b=s.index('private struct ChatAvatar:',a)
s=s[:a]+'''private enum ChatSettingsPage: String, Hashable {
    case name = "Name", instructions = "Instructions", memory = "Memory", model = "Model"
}
private struct ChatSettingsSheet: View {
    let client: ChatSessionsClient
    let record: ChatSessionRecord
    let saved: (ChatSessionRecord) -> Void
    @State private var name: String
    @State private var instructions: String
    @State private var memory: String
    @State private var model: String
    @State private var busy = false
    @State private var error: String?
    @Environment(\\.dismiss) private var dismiss
    init(client: ChatSessionsClient, record: ChatSessionRecord, saved: @escaping (ChatSessionRecord) -> Void) {
        self.client = client; self.record = record; self.saved = saved
        _name = State(initialValue: record.name); _instructions = State(initialValue: record.instructions)
        _memory = State(initialValue: record.memory); _model = State(initialValue: record.model ?? "")
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    NavigationLink(value: ChatSettingsPage.name) {
                        HStack(spacing: 12) {
                            ChatAvatar(name: name, size: 42, state: record.state)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(name).font(.system(size: 20, weight: .semibold)).foregroundStyle(.white)
                                Text(ChatPresentation.modelLabel(model)).font(.system(size: 13)).foregroundStyle(ChatColors.muted)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "pencil").font(.system(size: 15)).foregroundStyle(ChatColors.muted)
                        }.padding(.horizontal, 2).padding(.bottom, 2)
                    }.buttonStyle(.plain).accessibilityIdentifier("chat_settings_identity")
                    HStack(spacing: 8) {
                        shortcut(.instructions, icon: "pencil")
                        shortcut(.memory, icon: "doc.text")
                        shortcut(.model, icon: "cpu")
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        ChatSectionHeading(title: "Only this chat")
                        VStack(spacing: 0) {
                            settingsRow(.instructions, title: "Instructions", subtitle: instructions.isEmpty ? "How this chat should respond" : instructions, icon: "pencil")
                            Divider().overlay(ChatColors.hex(0x3A3A3C)).padding(.leading, 41)
                            settingsRow(.memory, title: "What it remembers", subtitle: memory.isEmpty ? "Private facts and preferences" : memory, icon: "doc.text")
                        }.background(ChatColors.field, in: RoundedRectangle(cornerRadius: 14))
                    }
                    Text("Instructions and memory stay with this conversation. Changes apply to your next message.")
                        .font(.system(size: 13)).foregroundStyle(ChatColors.muted).lineSpacing(3).padding(.horizontal, 2)
                    if record.state == "working" {
                        Text("Stop the current reply to change these settings.").font(.system(size: 13)).foregroundStyle(ChatColors.amber)
                    }
                }.padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 24)
            }.background(ChatColors.raised).navigationTitle("Chat")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }.disabled(busy).accessibilityIdentifier("chat_settings_cancel")
                    }
                }
                .navigationDestination(for: ChatSettingsPage.self) { page in editor(page) }
        }.tint(ChatColors.hex(0x409CFF)).preferredColorScheme(.dark)
            .interactiveDismissDisabled(busy)
            .presentationBackground(ChatColors.raised)
            .presentationCornerRadius(34).presentationDragIndicator(.visible)
            #if os(macOS)
            .frame(minWidth: 440, minHeight: 600)
            #endif
    }
    private func shortcut(_ page: ChatSettingsPage, icon: String) -> some View {
        NavigationLink(value: page) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 20))
                Text(page.rawValue).font(.system(size: 12))
            }.foregroundStyle(ChatColors.ink).frame(maxWidth: .infinity).frame(height: 64)
                .background(ChatColors.field, in: RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(.plain).accessibilityIdentifier("chat_settings_\\(page.rawValue.lowercased())_open")
    }
    private func settingsRow(_ page: ChatSettingsPage, title: String, subtitle: String, icon: String) -> some View {
        NavigationLink(value: page) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 17)).foregroundStyle(ChatColors.secondary).frame(width: 17)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 16)).foregroundStyle(.white)
                    Text(subtitle).font(.system(size: 13)).foregroundStyle(ChatColors.muted).lineLimit(1)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(ChatColors.hex(0x636366))
            }.padding(.horizontal, 14).padding(.vertical, 12).frame(minHeight: 72)
        }.buttonStyle(.plain).accessibilityIdentifier("chat_settings_\\(page.rawValue.lowercased())_row")
    }
    private func editor(_ page: ChatSettingsPage) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch page {
                case .name:
                    HStack(spacing: 12) {
                        ChatAvatar(name: name, size: 52)
                        TextField("Name", text: $name).textFieldStyle(.plain).font(.system(size: 20, weight: .semibold))
                            .padding(14).background(ChatColors.field, in: RoundedRectangle(cornerRadius: 14))
                            .accessibilityIdentifier("chat_settings_name")
                    }
                case .instructions:
                    ChatPrivateEditor(title: "Instructions", text: $instructions, identifier: "chat_settings_instructions",
                        hint: "How should this chat respond?", helper: "Private to this chat. Changes apply to your next message.", height: 220)
                case .memory:
                    ChatPrivateEditor(title: "Memory", text: $memory, identifier: "chat_settings_memory",
                        hint: "Facts and preferences to remember", helper: "Private facts and preferences. Changes apply to your next message.", height: 220)
                    if !record.summary.isEmpty {
                        ChatSectionHeading(title: "Conversation memory")
                        Text(record.summary).font(.system(size: 15)).lineSpacing(4).textSelection(.enabled)
                            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                            .background(ChatColors.field, in: RoundedRectangle(cornerRadius: 14)).accessibilityIdentifier("chat_summary")
                        Text("Older messages are summarized automatically. Your full history stays saved.").font(.system(size: 13)).foregroundStyle(ChatColors.muted)
                    }
                case .model:
                    ChatSectionHeading(title: "Claude Code")
                    ChatModelPicker(selection: $model).accessibilityIdentifier("chat_settings_model")
                    Text("This model answers your next message.").font(.system(size: 13)).foregroundStyle(ChatColors.muted)
                }
                if record.state == "working" { Text("Stop the current reply to change these settings.").font(.callout).foregroundStyle(ChatColors.amber) }
                if let error { Text(error).font(.callout).foregroundStyle(ChatColors.amber).accessibilityIdentifier("chat_settings_error") }
            }.disabled(busy || record.state == "working").padding(16)
        }.scrollDismissesKeyboard(.interactively).background(ChatColors.raised).navigationTitle(page.rawValue)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "Saving…" : "Save") { Task { await save() } }
                        .disabled(busy || record.state == "working" || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("chat_settings_save")
                }
            }
    }
    private func save() async {
        busy = true; error = nil; defer { busy = false }
        do { saved(try await client.save(record, name: name, instructions: instructions, memory: memory, model: model)) }
        catch { self.error = error.localizedDescription }
    }
}
private struct ChatSectionHeading: View {
    let title: String
    var body: some View {
        Text(title.uppercased()).font(.system(size: 12, weight: .semibold)).tracking(0.48)
            .foregroundStyle(ChatColors.muted).padding(.horizontal, 2)
    }
}
private struct ChatPrivateEditor: View {
    let title: String
    @Binding var text: String
    let identifier: String
    let hint: String
    let helper: String
    var height: CGFloat = 110
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ChatSectionHeading(title: title)
            TextEditor(text: $text).scrollContentBackground(.hidden)
                .font(.system(size: 15)).lineSpacing(4).foregroundStyle(ChatColors.ink)
                .padding(.horizontal, 8).padding(.vertical, 6).frame(minHeight: height)
                .background(ChatColors.field, in: RoundedRectangle(cornerRadius: 14))
                .overlay(alignment: .topLeading) {
                    if text.isEmpty { Text(hint).font(.system(size: 15)).foregroundStyle(ChatColors.muted).padding(.horizontal, 13).padding(.top, 14).allowsHitTesting(false) }
                }.accessibilityLabel(title).accessibilityIdentifier(identifier)
            Text(helper).font(.system(size: 13)).foregroundStyle(ChatColors.muted).lineSpacing(3).padding(.horizontal, 2)
        }
    }
}
private struct ChatModelPicker: View {
    @Binding var selection: String
    var body: some View {
        Picker("Model", selection: $selection) {
            Text("Default").tag("")
            Text("Sonnet").tag("sonnet")
            Text("Opus").tag("opus")
            if !["", "sonnet", "opus"].contains(selection) { Text(selection).tag(selection) }
        }.pickerStyle(.segmented)
    }
}

''' + s[b:]
p.write_text(s)
p=Path('ios/LFGCore/Sources/LFGCore/ChatSessions.swift');s=p.read_text().replace('create(name: String, instructions: String, memory: String)', 'create(name: String, instructions: String, memory: String, model: String = "")').replace('struct Input: Encodable { let name: String; let instructions: String; let memory: String }', 'struct Input: Encodable { let name: String; let instructions: String; let memory: String; let model: String }').replace('Input(name: name, instructions: instructions, memory: memory)', 'Input(name: name, instructions: instructions, memory: memory, model: model)');p.write_text(s)
