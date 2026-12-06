import LFGCore
import SwiftUI

enum ActiveSheet: String, Equatable, Identifiable {
    case directory
    case host
    case model

    var id: String { rawValue }

    /// Detent for this picker. Directory and model are long, searchable lists and
    /// want the full sheet; the host list is a couple of rows, so a system medium
    /// detent keeps it near the design's short panel without a fixed pixel height.
    var detents: Set<PresentationDetent> {
        switch self {
        case .directory, .model: [.large]
        case .host: [.medium]
        }
    }
}

/// A full-screen new-session draft. The first message starts the session and
/// owner continues to come from Settings.
struct NewSessionView: View {
    @Environment(SessionStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var autofocusComposer = false
    var purpose: SessionCreationPurpose = .conversation
    @State private var selectedPurpose: SessionCreationPurpose?
    private var activePurpose: SessionCreationPurpose { selectedPurpose ?? purpose }
    /// Set by an `lfg://new` link; applied once, then cleared.
    @Binding var prefill: NewSessionPrefill?
    /// The link being applied, so a slower earlier link can't overwrite a newer one.
    @State private var appliedPrefillID: UUID?
    var onCreated: (String?) -> Void

    // Agent remains part of creation state even though the standalone picker is
    // intentionally absent. Phase B's grouped model picker will update it.
    @State private var agent: AgentKind = .claude
    @State private var model = ""
    @State private var cwd = ""
    @State private var cwdLabel = "Directory"
    @State private var draft = ""
    @State private var starting = false
    @State private var activeSheet: ActiveSheet?
    @State private var edgeSwipeDismissed = false
    /// Snapshot taken when a sheet opens so ✕ can revert. Selection is applied
    /// live as rows are tapped, so "confirm" is really dismiss-and-keep.
    @State private var revertState: (cwd: String, label: String, host: Host?, agent: AgentKind,
                                     model: String, modelWasExplicit: Bool)?
    /// Whether the user has picked a model by hand in THIS draft. Once they have,
    /// changing the directory must not overwrite it — a deliberate choice outranks
    /// an inferred one, and silently undoing it is the worse failure.
    @State private var modelPickedExplicitly = false
    @State private var showAddDirectory = false
    @State private var addDirectoryPath = ""

    /// The host the session will be created on (multi-host). Defaults to the
    /// default host, or a reachable one when the default is offline.
    @State private var selectedHost: Host?

    private var selectedHostIsReachable: Bool {
        guard let selectedHost else { return false }
        return store.hostStateByHost[selectedHost.id]?.isLive == true
    }

    private var emptyDraftState: some View {
        EmptyDraftState(
            title: activePurpose == .scheduledTask ? "What would you like to schedule?" : "Describe a task to start",
            subtitle: activePurpose == .scheduledTask ? "Work out the details with your agent in a session." : "Your first message kicks off the session.")
    }

    var body: some View {
        ZStack(alignment: .top) {
            NewSessionPalette.canvas
                .ignoresSafeArea()

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    CircularBackButton { dismiss() }

                    Picker("Create", selection: Binding(
                        get: { activePurpose }, set: { selectedPurpose = $0 }
                    )) {
                        Text("New session").tag(SessionCreationPurpose.conversation)
                        Text("New task").tag(SessionCreationPurpose.scheduledTask)
                    }
                    .pickerStyle(.segmented)
                    .disabled(starting)
                    .accessibilityIdentifier("creationPurposePicker")
                    .frame(maxWidth: 320)
                    .frame(maxWidth: .infinity)

                    Color.clear
                        .frame(width: 38, height: 38)
                        .accessibilityHidden(true)
                }
                .frame(height: 38)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

                // An iPad in landscape with the keyboard up leaves less height
                // than the hint plus the composer need. A fixed hint overflowed
                // the screen and pushed the composer's bottom row under the
                // keyboard, so the hint steps down to what fits.
                ViewThatFits(in: .vertical) {
                    emptyDraftState.padding(.top, 74)
                    emptyDraftState.padding(.top, 16)
                    Color.clear.frame(height: 0)
                }

                Spacer(minLength: 0)
            }
        }
        // The hidden navigation bar prevents UIKit edge recognizers from seeing
        // this screen's left-edge touch. Keep the fallback in SwiftUI and attach
        // it before the composer safe-area inset so text editing stays isolated.
        .modifier(CompactEdgeSwipeDismissModifier(
            isEnabled: horizontalSizeClass != .regular,
            activeSheet: activeSheet,
            showAddDirectory: showAddDirectory,
            didDismiss: $edgeSwipeDismissed,
            dismiss: dismiss
        ))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            NewSessionComposer(
                text: $draft,
                activeSheet: $activeSheet,
                directoryLabel: cwdLabel,
                hostLabel: selectedHost?.label ?? "Host",
                hostIsReachable: selectedHostIsReachable,
                modelLabel: ModelChipLabel.model(model),
                sending: starting,
                autofocus: autofocusComposer
            ) { text, attachments in
                Task { await start(text: text, attachments: attachments) }
            }
            .padding(.horizontal, 12)
            // The session view's reading column, so the composer keeps its
            // width when the session it starts opens. Board `ip-new`.
            .frame(maxWidth: ReadableColumn.maxWidth)
            .frame(maxWidth: .infinity)
        }
        .sheet(item: $activeSheet) { kind in
            sheet(for: kind)
                .presentationDetents(kind.detents)
        }
        .onChange(of: activeSheet) { old, new in
            // Snapshot on open so ✕ can revert; clear on close.
            if new != nil, revertState == nil {
                revertState = (cwd, cwdLabel, selectedHost, agent, model, modelPickedExplicitly)
                if new == .model {
                    Task {
                        await store.loadModelCatalog(for: selectedHost)
                        guard activeSheet == .model, !modelPickedExplicitly else { return }
                        let selection = AgentModelSelection(agent: agent, model: model)
                            .reconciled(with: store.modelCatalog(for: selectedHost))
                        agent = selection.agent
                        model = selection.model
                    }
                }
            } else if new == nil {
                // A swipe-to-dismiss is also a keep/confirm path. Cancel first
                // restores the snapshot, so persisting here covers every sheet
                // dismissal without letting a cancelled row replace the preference.
                // Only a hand-picked model updates the global memory. Without the
                // flag, merely opening and dismissing the sheet would write back
                // whatever the *directory* inferred, and "what the user last chose"
                // would decay into "what the last directory happened to run".
                if old == .model, modelPickedExplicitly {
                    settings.noteNewSessionModelSelection(agent: agent, model: model)
                }
                revertState = nil
            }
        }
        .alert("Add directory", isPresented: $showAddDirectory) {
            // A filesystem path is not prose. Left with the alert's defaults this
            // field autocapitalizes and autocorrects, so typing a real path on the
            // software keyboard quietly rewrites directory names ("eugenechan"
            // draws a spellcheck underline) and the send then 400s on a path the
            // user never typed. `.URL` also puts "/" and "." on the main keyboard.
            TextField("/Users/you/project", text: $addDirectoryPath)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .textContentType(.URL)
            Button("Cancel", role: .cancel) { addDirectoryPath = "" }
            Button("Use") {
                let p = addDirectoryPath.trimmingCharacters(in: .whitespaces)
                addDirectoryPath = ""
                guard !p.isEmpty else { return }
                selectDirectory(path: p, label: (p as NSString).lastPathComponent)
                closeSheet()
            }
        } message: {
            Text("Type the full path to an existing directory on the host.")
        }
        .toolbar(.hidden, for: .navigationBar)
        .preferredColorScheme(.dark)
        // Deliberately NO `.accessibilityIdentifier` on this container: SwiftUI
        // propagates a container's identifier to every descendant element, which
        // made all ten child ids report "newSession.root" and left the whole
        // automation contract unqueryable.
        .task {
            // A fresh directory starts on Claude Default while metadata loads.
            agent = .claude
            model = ""
            // A link's text, host and path show before anything is loaded.
            let linked = applyPrefillNow()
            if store.repos.isEmpty || store.root.isEmpty {
                await store.loadCreateMetadata()
            }
            if cwd.isEmpty {
                cwd = store.inbox
                cwdLabel = store.inbox.isEmpty ? "Directory" : "Inbox"
            }
            // Now that a directory is on screen, let it speak for the model. Runs
            // once, after the directory resolves — deliberately not bound to
            // `store.sessions`, so a background refresh can never flip the chip
            // while the user is composing.
            applyInferredModel(for: cwd)
            if selectedHost == nil {
                selectedHost = fallbackHost
            }
            // The inferred/remembered model may be newer than the bundled list,
            // so only the host's own catalog can say whether it is still offered.
            // `refresh: false` serves the host's cached discovery. A failed load
            // leaves the chip alone; `start` reconciles again before creating.
            await store.loadModelCatalog(for: selectedHost, refresh: false)
            if store.hasModelCatalog(for: selectedHost) {
                model = AgentModelSelection(agent: agent, model: model)
                    .reconciled(with: store.modelCatalog(for: selectedHost)).model
            }
            // After the directory list has loaded, so a spoken project name can
            // resolve against the host's repos.
            if let linked { await finishPrefill(linked) }
        }
        // A link that arrives while this screen is already open replaces the draft.
        .onChange(of: prefill?.id) { _, _ in
            guard let linked = applyPrefillNow() else { return }
            Task { await finishPrefill(linked) }
        }
    }

    /// The host a fresh New Session starts on: the live default, else the marked
    /// default, else the first configured host.
    private var fallbackHost: Host? {
        HostStore.defaultHost(settings.hosts) {
            store.hostStateByHost[$0.id]?.isLive == true
        } ?? settings.hosts.first { $0.isDefault } ?? settings.hosts.first
    }

    /// Fill the composer, directory, host and model from an `lfg://new` link.
    /// Never sends — starting the session stays a tap on send. The link replaces
    /// the whole draft: anything it leaves out or names wrongly falls back to
    /// what a freshly opened screen shows, so a second link never inherits the
    /// first one's project, host or model.
    ///
    /// In two steps. This one, synchronous, applies everything that needs nothing
    /// from the host: the text, the host and a directory given as a path. It used
    /// to wait for the directory list and model catalog too, and right after the
    /// app returned from the background those took ~6s — the screen sat blank on
    /// Inbox, and text typed meanwhile was overwritten when the link landed
    /// (`bug-reports/022`). `finishPrefill` does the rest once they have loaded.
    private func applyPrefillNow() -> NewSessionPrefill? {
        guard let request = prefill else { return nil }
        prefill = nil
        appliedPrefillID = request.id
        selectedPurpose = .conversation
        let link = request.link
        draft = link.prompt ?? ""
        selectedHost = NewSessionLinkHints.host(for: link.host, in: settings.hosts) ?? fallbackHost
        agent = .claude
        model = ""
        modelPickedExplicitly = false
        if let path = NewSessionDirectoryHint.pathCandidate(for: link.directory) {
            selectDirectory(path: path.path, label: path.name)
        }
        return request
    }

    /// The parts of a link that need the host's lists: a directory given by name
    /// (or none, which means Inbox), a listed path's display name, and the model.
    /// Never touches the text, so anything typed since the link landed stays.
    private func finishPrefill(_ request: NewSessionPrefill) async {
        guard appliedPrefillID == request.id else { return }   // a newer link took over
        let link = request.link
        let target = NewSessionDirectoryHint.directory(
            for: link.directory,
            in: allDirectories.map { .init(name: $0.name, path: $0.path) },
            inbox: store.inbox)
        if NewSessionDirectoryHint.pathCandidate(for: link.directory) == nil {
            selectDirectory(path: target.path, label: target.name)
        } else if cwd == target.path {
            cwdLabel = target.name
        }
        guard link.agent != nil || link.model != nil else { return }
        // Resolve against whatever catalog is cached so the chip is right at once,
        // then again against the chosen host's live catalog, which is where
        // current model ids (and spoken names for them) actually resolve.
        applyLinkedModel(link)
        await store.loadModelCatalog(for: selectedHost, refresh: false)
        guard appliedPrefillID == request.id else { return }   // a newer link took over
        applyLinkedModel(link)
    }

    /// A linked model counts as picked by hand, so the directory's inferred
    /// model can't replace it.
    private func applyLinkedModel(_ link: NewSessionLink) {
        guard let selection = NewSessionLinkHints.modelSelection(
            agent: link.agent, model: link.model,
            catalog: store.modelCatalog(for: selectedHost)) else { return }
        agent = selection.agent
        model = selection.model
        modelPickedExplicitly = true
    }

    // MARK: Pickers

    /// Every directory the picker can offer: the Root/Inbox fallbacks the shipping
    /// menu had, the host's scanned repos, and every directory that actually has a
    /// session (see `sessionDirectories`).
    private var allDirectories: [DirectoryEntry] {
        var out: [DirectoryEntry] = []
        if !store.root.isEmpty { out.append(DirectoryEntry(name: "Root", path: store.root)) }
        if !store.inbox.isEmpty { out.append(DirectoryEntry(name: "Inbox", path: store.inbox)) }
        out.append(contentsOf: store.repos.map { DirectoryEntry(name: $0.name, path: $0.cwd) })
        // Appended, not interleaved: the scanned repos keep the order the host
        // sorted them in, and the extras land underneath rather than shuffling a
        // list the user has built muscle memory for. Search covers both.
        let known = Set(out.map(\.path))
        out.append(contentsOf: sessionDirectories.filter { !known.contains($0.path) })
        return out
    }

    /// Directories that have (or had) a session, derived from the session list.
    ///
    /// `store.repos` is a one-level scan of the host's repos root for `.git`
    /// directories, so it misses every other place work actually happens: a
    /// session started from the CLI or a tmux pane on the host, a subdirectory of
    /// a repo, a scratch folder, or a path this client itself typed into "Add
    /// directory by path…". Those were unpickable — you could start a session
    /// there once and then never select that directory again.
    ///
    /// `store.sessions` is live + optimistic + closed, already fanned out across
    /// every configured host, so this covers host-started sessions too: their
    /// transcripts carry a `cwd` and surface in the closed/resumable set. It is
    /// deliberately NOT filtered to `selectedHost` — closed sessions carry no host
    /// attribution at all (`hostBySession` is populated for live sessions only), so
    /// filtering would silently drop most of this list rather than sharpen it.
    private var sessionDirectories: [DirectoryEntry] {
        var seen = Set<String>()
        var out: [DirectoryEntry] = []
        for session in store.sessions {
            guard let path = session.cwd?.trimmingCharacters(in: .whitespaces),
                  !path.isEmpty, seen.insert(path).inserted else { continue }
            let name = (path as NSString).lastPathComponent
            out.append(DirectoryEntry(name: name.isEmpty ? path : name, path: path))
        }
        return out.sorted {
            // Basename first so it reads like the rest of the list, then full path
            // to keep two same-named directories in a stable, predictable order.
            ($0.name.lowercased(), $0.path) < ($1.name.lowercased(), $1.path)
        }
    }

    /// MRU entries, resolved to a display name. Falls back to the last path
    /// component for directories added by path that aren't in `allDirectories`.
    private var recentDirectories: [DirectoryEntry] {
        settings.recentDirs.map { path in
            allDirectories.first { $0.path == path }
                ?? DirectoryEntry(name: (path as NSString).lastPathComponent, path: path)
        }
    }

    @ViewBuilder
    private func sheet(for kind: ActiveSheet) -> some View {
        switch kind {
        case .directory:
            DirectorySheet(
                recents: recentDirectories,
                all: allDirectories,
                selectedPath: cwd,
                // A single-choice list: the tap IS the decision, so it closes the
                // sheet. ✓ stays for dismiss-and-keep, ✕ still reverts.
                onSelect: { entry in
                    selectDirectory(path: entry.path, label: entry.name)
                    closeSheet()
                },
                onAddByPath: { showAddDirectory = true },
                onConfirm: closeSheet,
                onCancel: revertSheet
            )
        case .host:
            HostSheet(
                hosts: settings.hosts,
                hostStates: store.hostStateByHost,
                selectedHostID: selectedHost?.id,
                onSelect: { selectedHost = $0 },
                onConfirm: closeSheet,
                onCancel: revertSheet
            )
        case .model:
            ModelSheet(
                selectedAgent: agent,
                selectedModel: model,
                catalog: store.modelCatalog(for: selectedHost),
                onSelect: { kind, name in
                    agent = kind
                    model = name
                    modelPickedExplicitly = true
                    closeSheet()
                },
                onConfirm: closeSheet,
                onCancel: revertSheet
            )
        }
    }

    private func closeSheet() {
        activeSheet = nil
    }

    /// ✕ and scrim-tap restore whatever was selected when the sheet opened.
    private func revertSheet() {
        if let r = revertState {
            cwd = r.cwd
            cwdLabel = r.label
            selectedHost = r.host
            agent = r.agent
            model = r.model
            modelPickedExplicitly = r.modelWasExplicit
        }
        closeSheet()
    }

    /// Pick a directory and, unless the user has already chosen a model by hand,
    /// re-default the agent/model to whatever the newest session in that directory
    /// ran on. The single entry point for every way a directory gets chosen — the
    /// picker and the add-by-path alert — so the two can't drift.
    private func selectDirectory(path: String, label: String) {
        cwd = path
        cwdLabel = label
        applyInferredModel(for: path)
    }

    /// Directory-derived default. A no-op once the model has been picked by hand,
    /// with Claude Default when this directory has no usable history.
    private func applyInferredModel(for path: String) {
        guard !modelPickedExplicitly else { return }
        let inferred = AgentModelSelection.inferred(
            forCwd: path,
            in: store.sessions,
            fallback: settings.lastNewSessionModelSelection,
            catalog: store.modelCatalog(for: selectedHost))
        agent = inferred.agent
        model = inferred.model
    }

    private func start(text: String, attachments: [ComposerAttachment]) async {
        // Claim the tap FIRST, before any readiness check.
        //
        // The old order tested `cwd` before setting `starting`, so a send fired
        // before the directory metadata had landed hit `guard !cwd.isEmpty` and
        // returned having done nothing at all: no spinner, no error, no sheet.
        // The tap simply vanished. `cwd` is populated from `store.inbox` in this
        // view's `.task`, which is a network round-trip, so every tap before that
        // resolved was swallowed — which is exactly the "I press send and nothing
        // happens, so I keep pressing until it finally opens" report. The tap that
        // eventually "worked" was just the first one to land after the metadata.
        guard !starting else { return }
        starting = true

        // Resolve the directory on demand instead of bailing. The FIRST tap should
        // start the session, not merely be the one that discovers we weren't ready.
        var dir = cwd
        if dir.isEmpty {
            if store.inbox.isEmpty { await store.loadCreateMetadata() }
            dir = store.inbox
            if !dir.isEmpty {
                cwd = dir
                cwdLabel = "Inbox"
            }
        }
        // Still nothing — the host is unreachable, so there is no directory list to
        // default from. Hand the user the picker rather than failing silently: a
        // tap must always produce a visible result.
        guard !dir.isEmpty else {
            starting = false
            activeSheet = .directory
            return
        }

        // A persisted selection can outlive the host that advertised it. Re-run
        // reconciliation at the request boundary so starting without reopening
        // the model sheet cannot submit an ID this host does not advertise.
        // Load first if needed: the bundled fallback stands in for a missing
        // catalog, and reconciling against it turns gpt-6.1-sol into gpt-5.6-sol.
        // Usually a no-op, since `.task` already loaded it.
        if !store.hasModelCatalog(for: selectedHost) {
            await store.loadModelCatalog(for: selectedHost, refresh: false)
        }
        let selection = AgentModelSelection(agent: agent, model: model)
            .reconciled(with: store.modelCatalog(for: selectedHost))
        agent = selection.agent
        model = selection.model
        let req = NewSessionRequest(cwd: dir, prompt: text, agent: selection.agent.rawValue,
                                    model: selection.model, user: settings.defaultOwner,
                                    purpose: activePurpose, timezone: activePurpose == .scheduledTask ? TimeZone.current.identifier : nil)
        // Preserve the load-bearing optimistic path and its navigation order.
        // Promote this cwd in the MRU list so it surfaces under RECENT next time.
        settings.noteRecentDir(dir)
        let placeholder = store.startOptimistic(req, on: selectedHost, attachments: attachments)
        onCreated(placeholder)
        dismiss()
    }
}

private struct CompactEdgeSwipeDismissModifier: ViewModifier {
    let isEnabled: Bool
    let activeSheet: ActiveSheet?
    let showAddDirectory: Bool
    @Binding var didDismiss: Bool
    let dismiss: DismissAction

    func body(content: Content) -> some View {
        if isEnabled {
            content.simultaneousGesture(edgeSwipeDismissGesture)
        } else {
            content
        }
    }

    private var edgeSwipeDismissGesture: some Gesture {
        DragGesture(minimumDistance: 30, coordinateSpace: .local)
            .onChanged { value in
                guard shouldDismissFromEdgeSwipe(value) else { return }
                didDismiss = true
                dismiss()
            }
            .onEnded { _ in
                didDismiss = false
            }
    }

    private func shouldDismissFromEdgeSwipe(_ value: DragGesture.Value) -> Bool {
        activeSheet == nil
            && !showAddDirectory
            && !didDismiss
            && value.startLocation.x <= 24
            && value.translation.width >= 80
            && abs(value.translation.height) <= value.translation.width * 0.6
    }
}
