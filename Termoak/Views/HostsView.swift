import TermoakKit
import SwiftUI
import UniformTypeIdentifiers

/// Hosts in the style of Termius: search, groups as rows above the hosts and
/// each host with its colored avatar. Tapping a host connects; holding it or
/// swiping shows its actions. "Select" picks several to connect to them at
/// once, move them to a group or a vault, or delete them. With `groupId`,
/// the contents of a group. With `shortcuts` (the root of the vault on the
/// phone), the other sections of the vault go as tiles at the top. At the
/// root, the account switcher and the vault chips. With `desktop` (iPad,
/// regular width) it is the desktop app's Hosts view instead: a header with
/// the search and the buttons, group chips and the hosts as cards in a grid,
/// and the host editor in a panel on the right.
struct HostsView: View {
    let groupId: String?
    /// Account of the group (`nil`: This device, or the root).
    var groupAccountId: String? = nil
    var shortcuts = false
    /// The desktop layout's grid (only at the root).
    var desktop = false

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var account: Accounts
    @EnvironmentObject private var sessions: Sessions
    @EnvironmentObject private var settings: AppSettings

    @State private var hosts: [SshHost] = []
    @State private var groups: [HostGroup] = []
    @State private var deviceItems = false
    @State private var counts: [VaultSection: Int] = [:]
    @State private var query = ""
    @State private var editing: HostEdit?
    @State private var filesHost: SshHost?
    @State private var tunnelsHost: SshHost?
    /// Teams security: Request access for a host, or an access policy to edit.
    @State private var requestingAccess: SshHost?
    @State private var editingPolicy: PolicyTarget?
    @State private var certifying: SshHost?
    /// The 2FA banner's "Set up two-step verification".
    @State private var twoFactorFor: String?
    @ObservedObject private var accessBook = AccessBook.shared
    /// A host being tested from the server through its private network.
    @State private var networkTesting: SshHost?
    @State private var deleting: SshHost?
    @State private var editedGroup: GroupEdit?
    @State private var deletingGroup: HostGroup?
    @State private var generatingKey = false
    @State private var importingKey = false
    @State private var importingConfig = false
    @State private var exporting = false
    /// Quick connect (the bolt button or the + menu).
    /// A host's actions opened with the keyboard (menu key or Shift+F10).
    @State private var keyMenuHost: SshHost?
    @State private var quickConnecting = false
    @State private var transferring: TransferRequest?
    @State private var addingAccount = false
    /// An account to sign in again, or whose email code is pending.
    @State private var resuming: AccountInfo?
    @State private var managingAccounts = false
    @State private var showingVaults = false
    @State private var showingCloudSync = false
    /// What the server of each account can do.
    @ObservedObject private var serverBook = E2eeBook.shared
    @State private var notice: Notice?
    /// A short message at the bottom ("Address copied").
    @State private var toast: String?
    /// A Use-only host whose details are on screen ("View").
    @State private var viewing: SshHost?
    /// The selected hosts, while a snippet to run on them is chosen.
    @State private var snippetPick: HostBatch?
    /// The snippet chosen for the selected hosts.
    @State private var snippetRun: SnippetRun?
    /// Selecting several hosts (by `SshHost.key`).
    @State private var editMode: EditMode = .inactive
    @State private var selection: Set<String> = []
    @State private var deletingSelection = false
    /// Host highlighted with a hardware keyboard (by `SshHost.key`).
    @State private var cursor: String?
    @ObservedObject private var keyboard = HardwareKeyboard.shared
    /// Desktop layout: the chip chosen above the grid.
    @State private var chip: HostChip = .all
    /// Desktop layout: cards per row (for ↑/↓).
    @State private var gridColumns = 1
    /// In view (not under a group pushed over it): the status dots check.
    @State private var onScreen = false
    @FocusState private var searchFocused: Bool

    private var selecting: Bool { editMode.isEditing }
    private var isRoot: Bool { groupId == nil }

    /// The list selects only while selecting.
    private var selectionBinding: Binding<Set<String>>? {
        selecting ? $selection : nil
    }

    /// The selected hosts, in the order of the list.
    private var selectedHosts: [SshHost] {
        hosts.filter { selection.contains($0.key) }.sorted(by: listOrder)
    }

    private var group: HostGroup? { groups.first { $0.id == groupId && $0.accountId == groupAccountId } }

    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    /// An address typed in the search (`user@host:port`, `ssh://…`,
    /// `telnet://…`, `telnet host port`) that matches no host: quick connect
    /// to it.
    private var quickTarget: QuickTarget? {
        guard searching, visible.isEmpty else { return nil }
        return QuickTarget.parse(query)
    }

    /// Groups whose hosts are shown inside them (of the same account).
    private func hasGroup(_ h: SshHost) -> Bool {
        groups.contains { $0.id == h.groupId && $0.accountId == h.accountId }
    }

    private var visible: [SshHost] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return hosts.filter { h in
            if searching {
                return [h.label, h.address, h.settings.username ?? "", h.tags.joined(separator: " ")]
                    .contains { $0.lowercased().contains(q) }
            }
            if let groupId { return h.groupId == groupId && h.accountId == groupAccountId }
            return !hasGroup(h)
        }
        .sorted(by: listOrder)
    }

    /// The hosts on screen, for the status dots.
    private var probedHosts: [SshHost] {
        desktop ? gridSections.flatMap(\.hosts) : visible
    }

    /// Favorites first, then by name.
    private func listOrder(_ a: SshHost, _ b: SshHost) -> Bool {
        if a.favorite != b.favorite { return a.favorite }
        return a.label.localizedCaseInsensitiveCompare(b.label) == .orderedAscending
    }

    private var subgroups: [HostGroup] {
        guard !searching else { return [] }
        return groups.filter { g in
            if let groupId { return g.parentId == groupId && g.accountId == groupAccountId }
            return g.parentId == nil || !groups.contains { $0.id == g.parentId && $0.accountId == g.accountId }
        }
    }

    private func totalIn(_ g: HostGroup) -> Int {
        hosts.filter { $0.groupId == g.id && $0.accountId == g.accountId }.count
            + groups.filter { $0.parentId == g.id && $0.accountId == g.accountId }.reduce(0) { $0 + totalIn($1) }
    }

    /// With several accounts at the root, the hosts go in a section per
    /// account (This device first).
    private var sections: [HostSection] {
        let list = visible
        guard isRoot, account.showsAccountBadges, !searching else {
            return list.isEmpty ? [] : [HostSection(id: "all", title: searching ? String(localized: "hosts.results") : String(localized: "nav.hosts"), hosts: list)]
        }
        var out: [HostSection] = []
        let device = list.filter { $0.accountId == nil }
        if !device.isEmpty {
            out.append(HostSection(id: "device", title: String(localized: "accounts.this_device"), hosts: device))
        }
        for a in account.list {
            let mine = list.filter { $0.accountId == a.id }
            if !mine.isEmpty { out.append(HostSection(id: a.id, title: a.displayName, hosts: mine)) }
        }
        return out
    }

    private var title: String {
        if let group { return group.name }
        return shortcuts ? String(localized: "nav.vault") : String(localized: "nav.hosts")
    }

    var body: some View {
        // Split in parts: as one expression it is too much for the type checker.
        withDialogs(withMoreSheets(withSheets(withToolbar(content))))
            .hostNetworkTests($networkTesting) { flash($0) }
        .overlay(alignment: .bottom) { toastView }
        // Status dots (Settings → Host status): the hosts on screen.
        .hostStatusChecks(probedHosts, active: onScreen && !sessions.showing && !covered)
        .onDisappear { onScreen = false }
        .onAppear {
            onScreen = true
            load()
            if isRoot { account.sync() }
            openDemoScene()
        }
        .onReceive(account.vaultChanged) { load() }
        .onChange(of: account.vaultFilter) { _ in load() }
        .task {
            if isRoot { await sessions.refreshServer(accounts: activeAccounts) }
        }
        .onReceive(account.changes) { kind in
            guard isRoot, kind == "session" || kind == "lagged" else { return }
            Task { await sessions.refreshServer(accounts: activeAccounts) }
        }
    }

    // The toolbar in a .toolbar closure (not a @ToolbarContentBuilder property:
    // its if/else needs iOS 16 there).
    private func withToolbar<V: View>(_ view: V) -> some View {
        view.toolbar {
                if selecting {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(selectAllTitle) { toggleSelectAll() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("common.done") { endSelection() }
                    }
                    ToolbarItemGroup(placement: .bottomBar) { selectionActions }
                } else {
                    if isRoot {
                        ToolbarItem(placement: .navigationBarLeading) {
                            AccountSwitcher(onAdd: { addingAccount = true },
                                            onManage: { managingAccounts = true },
                                            onVaults: { showingVaults = true })
                        }
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        if isRoot {
                            Button { quickConnecting = true } label: { Image(systemName: "bolt.horizontal") }
                                .accessibilityLabel("quick_connect.title")
                        }
                        if account.syncing {
                            ProgressView()
                        } else if account.list.contains(where: { $0.status == .active }) && isRoot {
                            if !cloudAccounts.isEmpty {
                                Button { showingCloudSync = true } label: { Image(systemName: "cloud") }
                                    .accessibilityLabel("cloud.title")
                            }
                            Button { account.sync() } label: { Image(systemName: "arrow.triangle.2.circlepath") }
                                .accessibilityLabel("settings.sync")
                        }
                        if !hosts.isEmpty {
                            Button { startSelection(nil) } label: { Image(systemName: "checkmark.circle") }
                                .accessibilityLabel("hosts.select")
                        }
                        addMenu
                    }
                }
        }
    }

    /// Accounts whose server has cloud integrations (0.8).
    private var cloudAccounts: [AccountInfo] {
        account.list.filter { $0.status == .active && serverBook.cloud($0.id) }
    }

    private func withSheets<V: View>(_ view: V) -> some View {
        view
        // In the desktop layout the editor is a panel on the right.
        .sheet(item: Binding(get: { desktop ? nil : editing }, set: { editing = $0 }), onDismiss: load) { e in
            HostEditor(original: e.host, initialGroup: groupId, initialPlace: newPlace) { saved in
                // After the sheet has gone, the terminal comes up.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { connect(saved, onServer: false) }
            }
            .environmentObject(model).environmentObject(account).environmentObject(sessions)
        }
        .sheet(item: $editedGroup, onDismiss: load) { e in
            GroupEditor(original: e.group).environmentObject(model).environmentObject(account)
        }
        .sheet(isPresented: $generatingKey, onDismiss: load) {
            GenerateKeyView().environmentObject(model).environmentObject(account)
        }
        .sheet(isPresented: $importingKey, onDismiss: load) {
            ImportKeyView().environmentObject(model).environmentObject(account)
        }
        .sheet(item: $transferring, onDismiss: load) { r in
            TransferView(request: r).environmentObject(model).environmentObject(account)
        }
        .sheet(isPresented: $addingAccount) {
            LoginView(welcome: false) {}.environmentObject(account).environmentObject(settings)
        }
        .sheet(item: Binding(get: { resuming.map(ResumeItem.init) }, set: { resuming = $0?.account })) { r in
            LoginView(welcome: false, resume: r.account) {}.environmentObject(account).environmentObject(settings)
        }
        .sheet(isPresented: $managingAccounts) {
            NavigationView { AccountsView(closable: true) }
                .environmentObject(model).environmentObject(account).environmentObject(sessions).environmentObject(settings)
        }
        .sheet(isPresented: $showingVaults, onDismiss: load) {
            NavigationView { VaultsView(closable: true) }
                .environmentObject(model).environmentObject(account)
        }
        .sheet(isPresented: $showingCloudSync, onDismiss: load) {
            CloudSyncSheet(accounts: cloudAccounts) {
                load()
                account.sync()
            }
            .environmentObject(model).environmentObject(account)
        }
        .fullScreenCover(item: Binding(get: { filesHost.map(SelectedHost.init) }, set: { filesHost = $0?.host })) { e in
            FilesScreen(core: model.core, title: e.host.displayName, source: filesSource(e.host),
                        ops: HostOpsApi.of(e.host, core: model.core))
        }
        .sheet(item: Binding(get: { tunnelsHost.map(SelectedHost.init) }, set: { tunnelsHost = $0?.host }), onDismiss: load) { e in
            TunnelsView(host: e.host)
        }
        .sheet(isPresented: $quickConnecting, onDismiss: load) {
            QuickConnectView(onConnect: { host, strict in
                // After the sheet has gone, the terminal comes up.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { sessions.connect(host, strict: strict) }
            }, actions: paletteActions)
            .environmentObject(model)
            .environmentObject(account)
        }
        .sheet(item: Binding(get: { requestingAccess.map(SelectedHost.init) }, set: { requestingAccess = $0?.host })) { e in
            if let a = e.host.accountId, let info = accessBook.host(a, e.host.id) {
                RequestAccessSheet(accountId: a, hostId: e.host.id, hostLabel: e.host.displayName, need: info.need)
                    .environmentObject(model)
            }
        }
        .sheet(item: Binding(get: { twoFactorFor.map { AccountRef(id: $0) } }, set: { twoFactorFor = $0?.id })) { r in
            NavigationView {
                TwoFactorView(accountId: r.id)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("common.done") { twoFactorFor = nil } } }
            }
            .navigationViewStyle(.stack)
            .environmentObject(model).environmentObject(account)
        }
        .sheet(item: Binding(get: { certifying.map(SelectedHost.init) }, set: { certifying = $0?.host })) { e in
            HostCertificateView(host: e.host).environmentObject(model)
        }
        .sheet(item: $editingPolicy) { t in
            NavigationView {
                AccessPolicyEditor(vault: t.vault, kind: t.kind, targetId: t.id, name: t.name)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("common.done") { editingPolicy = nil } } }
            }
            .navigationViewStyle(.stack)
            .environmentObject(model).environmentObject(account)
        }
        .task(id: hosts.count) {
            // The window of hosts in vaults with access policies (asked once in a while, and after each event).
            for h in hosts.prefix(100) where h.accountId != nil && account.gates(h.accountId, h.vaultId).accessRules {
                await accessBook.ask(h.accountId!, h.id)
            }
        }
        .sheet(isPresented: $importingConfig, onDismiss: load) {
            ImportView().environmentObject(model).environmentObject(account)
        }
        .sheet(isPresented: $exporting) {
            ExportView().environmentObject(model).environmentObject(account)
        }
    }

    /// The details of a Use-only host and running a snippet on the selection.
    private func withMoreSheets<V: View>(_ view: V) -> some View {
        view
        .sheet(item: Binding(get: { viewing.map(SelectedHost.init) }, set: { viewing = $0?.host })) { e in
            HostDetailsView(host: e.host, strict: isStrict(e.host), onConnect: { onServer in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { connect(e.host, onServer: onServer) }
            }, canOpenOnServer: canOpenOnServer(e.host))
            .environmentObject(model).environmentObject(account)
        }
        .sheet(item: $snippetPick) { batch in
            SnippetPickerView { snippet in
                // One sheet after the other.
                snippetPick = nil
                endSelection()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    snippetRun = SnippetRun(snippet: snippet, hosts: batch.hosts)
                }
            }
            .environmentObject(model).environmentObject(account)
        }
        .sheet(item: $snippetRun) { run in
            SnippetSendView(snippet: run.snippet, initialTarget: .servers, initialHosts: run.hosts)
                .environmentObject(model)
                .environmentObject(sessions)
        }
    }

    /// "Address copied" for a moment.
    @ViewBuilder private var toastView: some View {
        if let toast {
            Text(verbatim: toast)
                .font(.subheadline.weight(.medium))
                .foregroundColor(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.black.opacity(0.8), in: Capsule())
                .padding(.bottom, 24)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

    private func flash(_ text: String) {
        withAnimation { toast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toast == text { withAnimation { toast = nil } }
        }
    }

    private func withDialogs<V: View>(_ view: V) -> some View {
        view
        .confirmationDialog(Text(verbatim: keyMenuHost?.displayName ?? ""),
                            isPresented: Binding(get: { keyMenuHost != nil }, set: { if !$0 { keyMenuHost = nil } }),
                            titleVisibility: .visible, presenting: keyMenuHost) { host in
            keyMenu(host)
        }
        .confirmationDialog(Text("hosts.delete.title \(deleting?.label ?? "")"),
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("common.delete", role: .destructive) { if let h = deleting { delete(h) } }
        } message: { Text(deleteMessage(deleting.map { [$0] } ?? [])) }
        .confirmationDialog(Text("hosts.group.delete.title \(deletingGroup?.name ?? "")"),
                            isPresented: Binding(get: { deletingGroup != nil }, set: { if !$0 { deletingGroup = nil } }),
                            titleVisibility: .visible) {
            Button("hosts.group.delete", role: .destructive) {
                if let g = deletingGroup {
                    do { try model.core.deleteGroup(id: g.id, accountId: g.accountId) } catch { show(error) }
                    load()
                    account.sync()
                }
            }
        } message: { Text("hosts.group.delete.message") }
        .confirmationDialog(Text("hosts.select.delete.title \(selectedHosts.count)"), isPresented: $deletingSelection,
                            titleVisibility: .visible) {
            Button("common.delete", role: .destructive) { deleteSelection() }
        } message: { Text(deleteMessage(selectedHosts)) }
        .alert(notice?.title ?? "", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("common.ok", role: .cancel) {}
        } message: { Text(notice?.message ?? "") }
    }

    @ViewBuilder private var content: some View {
        if desktop {
            desktopContent
        } else {
            ScrollViewReader { proxy in
                hostList.onChange(of: cursor) { key in
                    if let key { withAnimation { proxy.scrollTo(key) } }
                }
            }
        }
    }

    private var hostList: some View {
        // Selection only while selecting: otherwise a tap connects (or opens
        // the group), also on an iPad.
        List(selection: selectionBinding) {
            if shortcuts && !searching && !selecting {
                Section { shortcutTiles }
            }
            if isRoot && !searching && !selecting && account.showsVaults {
                Section {
                    VaultFilterBar(hasDeviceItems: deviceItems)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                        .listRowBackground(Color.clear)
                }
            }
            if isRoot && !searching && !selecting {
                if let pending = account.scoped.first(where: { $0.status == .needsSignIn || $0.status == .unverified }) {
                    Section { signInAgainBanner(pending) }
                }
                ForEach(syncProblems, id: \.account.id) { p in
                    Section { syncErrorBanner(p.account, p.message) }
                }
                if !sessions.onServer.isEmpty {
                    Section { serverNotice }
                }
                // Teams security: a team requires two-step verification from you.
                if !accessBook.team2faAll.isEmpty {
                    Section { Team2faBanner { twoFactorFor = accessBook.team2faAll.first?.account } }
                }
                // E2EE (0.7 phase 5c): locked here, a device asking for the key, members waiting for a vault key.
                if E2eeBook.shared.anySupported {
                    E2eeHomeBanners()
                }
            }
            if hosts.isEmpty && groups.isEmpty && !searching {
                Section { emptyState }
            }
            if let target = quickTarget {
                Section { quickConnectRow(target) }
            }
            if !subgroups.isEmpty && !selecting {
                Section("hosts.groups") {
                    ForEach(subgroups, id: \.key) { g in
                        NavigationLink { HostsView(groupId: g.id, groupAccountId: g.accountId) } label: {
                            GroupRow(group: g, total: totalIn(g), account: account.showsAccountBadges ? account.account(g.accountId) : nil,
                                     vault: account.showsVaults ? account.vault(g.accountId, g.vaultId) : nil)
                        }
                        .contextMenu { groupMenu(g) }
                        .swipeActions(edge: .trailing) {
                            if g.canEdit {
                                Button(role: .destructive) { deletingGroup = g } label: { Label("hosts.group.delete", systemImage: "trash") }
                                Button { editedGroup = GroupEdit(group: g) } label: { Label("common.edit", systemImage: "pencil") }
                                    .tint(.orange)
                            }
                        }
                    }
                }
            }
            ForEach(sections) { section in
                Section(section.title) {
                    ForEach(section.hosts, id: \.key) { host in hostRow(host) }
                }
            }
            if let g = group, isEmptyGroup {
                Section { emptyGroupState(g) }
            }
        }
        .listStyle(.insetGrouped)
        .environment(\.editMode, $editMode)
        .overlay {
            if searching && visible.isEmpty && quickTarget == nil {
                Text("hosts.search.no_results \(query)")
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding()
            }
        }
        .background(HostsKeyboard(active: keysActive, newHost: newHostShortcut, find: nil, onKey: handleKey))
        .searchable(text: $query, prompt: Text("hosts.search.prompt"))
        // Return in the search connects to a typed address no host matches.
        .onSubmit(of: .search) { if let target = quickTarget { quickConnect(target) } }
        .refreshable {
            account.sync()
            load()
        }
        .navigationTitle(selecting ? selectionTitle : title)
    }

    /// A host of the list, with its menu and swipe actions.
    private func hostRow(_ host: SshHost) -> some View {
        HostRow(host: host, selecting: selecting,
                account: account.showsAccountBadges ? account.account(host.accountId) : nil,
                vault: account.showsVaults ? account.vault(host.accountId, host.vaultId) : nil,
                showVault: account.showsVaults || (host.accountId == nil && !account.scoped.isEmpty),
                connected: connectedKeys.contains(host.key),
                onTag: selecting ? nil : { query = $0 }) {
            connect(host, onServer: false)
        }
        .contextMenu { menu(host) }
        .listRowBackground(keyboardHighlight(cursor == host.key))
        .id(host.key)
        .swipeActions(edge: .trailing) {
            if host.canEdit {
                Button(role: .destructive) { deleting = host } label: { Label("common.delete", systemImage: "trash") }
                Button { editing = HostEdit(host: host) } label: { Label("common.edit", systemImage: "pencil") }
                    .tint(.orange)
            }
        }
        .swipeActions(edge: .leading) {
            if host.canEdit {
                Button { toggleFavorite(host) } label: {
                    if host.favorite {
                        Label("hosts.menu.unfavorite", systemImage: "star.slash")
                    } else {
                        Label("hosts.menu.favorite", systemImage: "star")
                    }
                }
                .tint(Brand.amber)
            }
        }
    }

    /// Hosts with a terminal open (by `SshHost.key`): the dot on their icon.
    private var connectedKeys: Set<String> {
        Set(sessions.open.compactMap { s -> String? in
            guard let h = s.hostId else { return nil }
            if case .closed = s.state { return nil }
            return itemKey(s.accountId, h)
        })
    }

    /// Inside a group with nothing in it (no hosts nor groups).
    private var isEmptyGroup: Bool {
        guard let groupId, !searching else { return false }
        return !hosts.contains { $0.groupId == groupId && $0.accountId == groupAccountId }
            && !groups.contains { $0.parentId == groupId && $0.accountId == groupAccountId }
    }

    /// "This group is empty", and New host (it goes in the group).
    private func emptyGroupState(_ g: HostGroup) -> some View {
        EmptyState(
            icon: "folder",
            title: String(localized: "hosts.group.empty.title"),
            text: String(localized: "hosts.group.empty.text"),
            action: g.canEdit ? String(localized: "common.new_host") : nil
        ) { editing = HostEdit(host: nil) }
        .listRowBackground(Color.clear)
    }

    // MARK: Hardware keyboard

    /// Something covers the list (a sheet, an alert, the terminal...).
    private var covered: Bool {
        // One element at a time (a long || chain is slow to type-check).
        let shown: [Bool] = [
            sessions.showing, editing != nil, editedGroup != nil, generatingKey, importingKey, importingConfig, exporting, quickConnecting,
            transferring != nil, addingAccount, resuming != nil, managingAccounts, showingVaults,
            filesHost != nil, tunnelsHost != nil, deleting != nil, deletingGroup != nil, deletingSelection, notice != nil,
            viewing != nil, certifying != nil, snippetPick != nil, snippetRun != nil, keyMenuHost != nil,
        ]
        return shown.contains(true)
    }

    /// ↑/↓ and Return work in the list (in the grid, also when the search
    /// field lets go of the keyboard).
    private var keysActive: Bool { keyboard.connected && !covered && !selecting && !(desktop && searchFocused) }

    /// ⌘N: a new host (at the root of the vault).
    private var newHostShortcut: (() -> Void)? {
        guard isRoot, !covered else { return nil }
        return { editing = HostEdit(host: nil) }
    }

    /// ↑/↓ choose a host, Return (or Space) connects, Delete deletes it after
    /// asking, Esc lets go of it.
    private func handleKey(_ key: NavKey, _ modifiers: ModifierKeys) -> Bool {
        let grid = desktop ? gridSections : []
        let list = desktop ? grid.flatMap(\.hosts) : sections.flatMap(\.hosts)
        let host = list.first { $0.key == cursor }
        switch key {
        case .up, .down, .left, .right, .home, .end, .pageUp, .pageDown:
            // The grid moves in two dimensions; the list only up and down.
            if desktop {
                cursor = moveInGrid(cursor, in: grid.map { $0.hosts.map(\.key) }, columns: gridColumns, key)
                return true
            }
            guard key != .left && key != .right else { return false }
            cursor = moveHighlight(cursor, in: list.map(\.key), key)
            return true
        case .enter, .space:
            guard let host else { return false }
            connect(host, onServer: false)
            return true
        case .delete:
            guard let host, host.canEdit else { return false }
            deleting = host
            return true
        case .escape:
            guard cursor != nil else { return false }
            cursor = nil
            return true
        case .menu, .f10:
            // The menu key or Shift+F10: the highlighted host's actions.
            guard let host, key == .menu || modifiers.contains(.shift) else { return false }
            keyMenuHost = host
            return true
        default:
            return false
        }
    }

    private var selectAllTitle: String {
        let list = selectable
        return !list.isEmpty && selection.count == list.count
            ? String(localized: "hosts.select.none") : String(localized: "hosts.select.all")
    }

    private func toggleSelectAll() {
        let list = selectable
        if selection.count == list.count { selection = [] } else { selection = Set(list.map(\.key)) }
    }

    /// The hosts on screen (in the grid, those of every group shown).
    private var selectable: [SshHost] {
        desktop ? gridSections.flatMap(\.hosts) : visible
    }

    private var activeAccounts: [String] {
        account.list.filter { $0.status == .active }.map(\.id)
    }

    /// Where a new host or group goes: the open group's place, or the
    /// default one.
    private var newPlace: ItemPlace {
        if let group = targetGroup { return account.place(accountId: group.accountId, vaultId: group.vaultId) }
        return account.defaultPlace
    }

    /// Where new hosts and groups go: the open group, or the group chosen
    /// in the chips of the grid.
    private var targetGroup: HostGroup? {
        if desktop, case .group(let key) = chip { return groups.first { $0.key == key } }
        return group
    }

    private var selectionTitle: String {
        selection.isEmpty ? String(localized: "hosts.select.title") : String(localized: "hosts.select.count \(selectedHosts.count)")
    }

    /// The selected hosts all come from the same place (needed to move or
    /// copy them together).
    private var selectionPlace: ItemPlace? {
        let chosen = selectedHosts
        guard let first = chosen.first else { return nil }
        let p = account.place(accountId: first.accountId, vaultId: first.vaultId)
        return chosen.allSatisfy({ account.place(accountId: $0.accountId, vaultId: $0.vaultId) == p }) ? p : nil
    }

    /// Bottom bar while selecting: connect to all, move them, delete them.
    @ViewBuilder private var selectionActions: some View {
        let chosen = selectedHosts
        let editable = chosen.allSatisfy(\.canEdit)
        let sameAccount = Set(chosen.map { $0.accountId ?? "" }).count == 1
        Button { connectSelection() } label: {
            Label(String(localized: "hosts.select.connect \(chosen.count)"), systemImage: "terminal")
                .labelStyle(.titleAndIcon)
        }
        .disabled(chosen.isEmpty)
        Spacer()
        // Run a snippet on them (a terminal to each one).
        Button { snippetPick = HostBatch(hosts: chosen) } label: {
            Label("hosts.select.run_snippet", systemImage: "chevron.left.forwardslash.chevron.right")
        }
        .disabled(chosen.isEmpty)
        Spacer()
        Menu {
            if sameAccount && editable {
                let accountId = chosen.first?.accountId
                Section {
                    Button { move(chosen, to: nil) } label: { Label("host_editor.no_group", systemImage: "tray") }
                    ForEach(groups.filter { $0.accountId == accountId && $0.vaultId == chosen.first?.vaultId }, id: \.key) { g in
                        Button { move(chosen, to: g.id) } label: { Label(g.name, systemImage: "folder") }
                    }
                }
            }
            if !account.list.isEmpty, let place = selectionPlace {
                Section {
                    if editable {
                        Button { transferring = TransferRequest(hosts: chosen, from: place, mode: .move) } label: {
                            Label("transfer.move_to", systemImage: "arrow.right.square")
                        }
                    }
                    if chosen.allSatisfy({ !$0.isUseOnly }) {
                        Button { transferring = TransferRequest(hosts: chosen, from: place, mode: .copy) } label: {
                            Label("transfer.copy_to", systemImage: "plus.square.on.square")
                        }
                    }
                }
            }
        } label: {
            Label("hosts.select.move", systemImage: "folder")
        }
        .disabled(chosen.isEmpty || (!editable && selectionPlace == nil))
        Spacer()
        Button(role: .destructive) { deletingSelection = true } label: {
            Label("common.delete", systemImage: "trash")
        }
        .disabled(chosen.isEmpty || !editable)
    }

    private func startSelection(_ host: SshHost?) {
        selection = host.map { Set([$0.key]) } ?? []
        withAnimation { editMode = .active }
    }

    private func endSelection() {
        withAnimation { editMode = .inactive }
        selection = []
    }

    /// A terminal to each selected host (side by side on an iPad).
    private func connectSelection() {
        let chosen = selectedHosts
        guard !chosen.isEmpty else { return }
        endSelection()
        if chosen.count == 1 {
            connect(chosen[0], onServer: false)
        } else {
            // Strict Use-only hosts open through their server.
            let strict = chosen.filter { isStrict($0) }
            sessions.openLocal(chosen.filter { !isStrict($0) })
            strict.forEach { sessions.openOnServer($0) }
        }
    }

    private func move(_ chosen: [SshHost], to group: String?) {
        do {
            for var h in chosen where h.groupId != group {
                h.groupId = group
                _ = try model.core.saveHost(host: h, password: .keep)
            }
        } catch {
            show(error)
        }
        endSelection()
        load()
        account.sync()
    }

    private func deleteSelection() {
        do {
            for h in selectedHosts { try model.core.deleteHost(id: h.id, accountId: h.accountId) }
        } catch {
            show(error)
        }
        endSelection()
        load()
        account.sync()
    }

    /// Deleting a host of a shared vault deletes it for everyone in it.
    private func deleteMessage(_ chosen: [SshHost]) -> String {
        let shared = chosen.contains { h in
            guard let v = account.vault(h.accountId, h.vaultId) else { return false }
            return v.kind != .personal
        }
        return shared ? String(localized: "hosts.delete.message_shared") : String(localized: "hosts.delete.message")
    }

    /// "+": new host or group, a new key and the imports.
    private var addMenu: some View {
        Menu {
            Button { editing = HostEdit(host: nil) } label: { Label("common.new_host", systemImage: "server.rack") }
            Button { quickConnecting = true } label: { Label("quick_connect.title", systemImage: "bolt.horizontal") }
            Button(action: newGroup) {
                Label("hosts.group.new", systemImage: "folder.badge.plus")
            }
            Divider()
            Button { generatingKey = true } label: { Label("vault.new_key", systemImage: "key") }
            Menu {
                Button { importingConfig = true } label: { Label("vault.import.hosts", systemImage: "doc.text") }
                Button { importingKey = true } label: { Label("keychain.import.title", systemImage: "doc.on.clipboard") }
            } label: {
                Label("vault.import", systemImage: "square.and.arrow.down")
            }
            Button { exporting = true } label: { Label("vault.export", systemImage: "square.and.arrow.up") }
        } label: {
            Image(systemName: "plus")
        }
        .accessibilityLabel("vault.add")
    }

    /// The palette's actions of the hosts: new host or group, import, export.
    private var paletteActions: [PaletteAction] {
        [
            PaletteAction(key: "cmd:new_host", title: String(localized: "common.new_host"), symbol: "server.rack",
                          keywords: ["new", "host", "add"]) { editing = HostEdit(host: nil) },
            PaletteAction(key: "cmd:new_group", title: String(localized: "hosts.group.new"), symbol: "folder.badge.plus",
                          keywords: ["new", "group", "folder"]) { newGroup() },
            PaletteAction(key: "cmd:import", title: String(localized: "import.title"), symbol: "square.and.arrow.down",
                          keywords: ["import", "csv", "putty", "termius"]) { importingConfig = true },
            PaletteAction(key: "cmd:export", title: String(localized: "export.title"), symbol: "square.and.arrow.up",
                          keywords: ["export", "csv", "json"]) { exporting = true },
        ]
    }

    private func newGroup() {
        let p = newPlace
        editedGroup = GroupEdit(group: HostGroup(name: "", parentId: desktop ? targetGroup?.id : groupId,
                                                 accountId: p.accountId, vaultId: p.vaultId))
    }

    /// Keychain, port forwarding, snippets and known hosts, with how many
    /// there are of each.
    private var shortcutTiles: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
            ForEach(VaultSection.shortcuts) { s in
                NavigationLink { s.screen } label: { VaultTile(section: s, count: counts[s]) }
                    .buttonStyle(.plain)
            }
        }
        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
        .listRowBackground(Color.clear)
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            EmptyState(
                icon: "server.rack",
                title: account.syncing ? String(localized: "common.syncing") : String(localized: "hosts.empty.title"),
                text: !account.scoped.isEmpty
                    ? String(localized: "hosts.empty.text_synced")
                    : String(localized: "hosts.empty.text_local"),
                action: String(localized: "common.new_host")
            ) { editing = HostEdit(host: nil) }
            Button { importingConfig = true } label: {
                Label("hosts.empty.import", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.borderless)
            .padding(.top, -16)
            .padding(.bottom, 20)
        }
        .listRowBackground(Color.clear)
    }

    /// "Sign in again to sync" for an account whose session ended (its
    /// items stay usable offline), or "Enter the email code".
    private func signInAgainBanner(_ a: AccountInfo) -> some View {
        Button { resuming = a } label: {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                    .foregroundColor(Brand.amber)
                    .frame(width: 30, height: 30)
                    .background(Brand.amber.opacity(0.15), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(a.status == .unverified ? String(localized: "accounts.enter_code") : String(localized: "accounts.sign_in_again"))
                        .font(.subheadline.weight(.medium)).foregroundColor(.primary)
                    Text(verbatim: a.displayName).font(.caption).foregroundColor(.secondary)
                }
                Spacer(minLength: 0)
            }
        }
    }

    /// Signed-in accounts on screen whose last sync failed, with why.
    private var syncProblems: [(account: AccountInfo, message: String)] {
        account.scoped.filter { $0.status == .active }.compactMap { a in
            account.syncErrors[a.id].map { (account: a, message: $0) }
        }
    }

    /// "Couldn't sync · ana@example.com", the reason and Retry.
    private func syncErrorBanner(_ a: AccountInfo, _ message: String) -> some View {
        Button { account.sync(a.id) } label: {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.icloud")
                    .foregroundColor(Brand.amber)
                    .frame(width: 30, height: 30)
                    .background(Brand.amber.opacity(0.15), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("hosts.sync_failed").font(.subheadline.weight(.medium)).foregroundColor(.primary)
                    Text(verbatim: account.list.count > 1 ? "\(a.displayName) · \(message)" : message)
                        .font(.caption).foregroundColor(.secondary).lineLimit(3)
                }
                Spacer(minLength: 0)
                if account.syncingIds.contains(a.id) {
                    ProgressView()
                } else {
                    Text("common.retry").font(.subheadline.weight(.semibold)).foregroundColor(.accentColor)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// "Connect to user@host:2222": saved as a new host the first time.
    private func quickConnectRow(_ t: QuickTarget) -> some View {
        Button { quickConnect(t) } label: {
            HStack(spacing: 12) {
                Image(systemName: "bolt.horizontal.circle.fill")
                    .font(.system(size: 24))
                    .foregroundColor(t.isTelnet ? Brand.amber : .accentColor)
                    .frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text("quick_connect.connect_to \(t.display)")
                        .font(.subheadline.weight(.medium)).foregroundColor(.primary).lineLimit(1)
                    Text(t.isTelnet ? LocalizedStringKey("quick_connect.saved_as_host_telnet") : LocalizedStringKey("quick_connect.saved_as_host"))
                        .font(.caption).foregroundColor(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
                if t.isTelnet { TelnetBadge() }
            }
        }
        .accessibilityIdentifier("quick-connect-search")
    }

    /// Connects to an address typed in the search (a saved host with it, or a new one).
    private func quickConnect(_ t: QuickTarget) {
        do {
            let host = try account.quickConnectHost(t, among: hosts)
            query = ""
            load()
            connect(host, onServer: false)
        } catch {
            show(error)
        }
    }

    /// "☁ N sessions running on the server", with a button to go to them.
    private var serverNotice: some View {
        let n = sessions.onServer.count
        return Button { sessions.openRunningSessions() } label: {
            HStack(spacing: 12) {
                Image(systemName: "icloud")
                    .foregroundColor(.accentColor)
                    .frame(width: 30, height: 30)
                    .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text("hosts.server_sessions \(n)")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.primary)
                Spacer(minLength: 0)
                Text("common.open").font(.subheadline.weight(.semibold)).foregroundColor(.accentColor)
            }
        }
    }

    /// A server session can be opened for this host: its account is signed
    /// in (This-device hosts use the current account).
    private func canOpenOnServer(_ host: SshHost) -> Bool {
        if let a = account.account(host.accountId) { return a.status == .active }
        return account.loggedIn == true
    }

    /// ⌘ is held (a ⌘-click on a card selects it).
    private var commandHeld: Bool {
        HardwareKeyboard.shared.isPressed(0xE3) == true || HardwareKeyboard.shared.isPressed(0xE7) == true
    }

    /// The host's menu opened with the keyboard (menu key or Shift+F10): a
    /// context menu can't be opened from code, so its main actions as a list.
    @ViewBuilder private func keyMenu(_ host: SshHost) -> some View {
        Button("common.connect") { connect(host, onServer: false) }
        if desktop && !sessions.open.isEmpty {
            Button("hosts.menu.connect_split") { connectInSplit(host) }
        }
        if canOpenOnServer(host) && !host.isTelnet {
            Button("hosts.menu.persistent") { connect(host, onServer: true) }
        }
        if !host.isTelnet {
            Button("common.files_sftp") { filesHost = host }
        }
        if !isStrict(host) && !host.isTelnet {
            Button("common.tunnels") { tunnelsHost = host }
        }
        if host.canEdit {
            Button("common.edit") { editing = HostEdit(host: host) }
            Button(host.favorite ? LocalizedStringKey("hosts.menu.unfavorite") : LocalizedStringKey("hosts.menu.favorite")) {
                toggleFavorite(host)
            }
        } else {
            Button("hosts.menu.view") { viewing = host }
        }
        Button("hosts.select") { startSelection(host) }
        Button("hosts.menu.copy_address") {
            UIPasteboard.general.string = host.address
            flash(String(localized: "hosts.address_copied"))
        }
        if host.canEdit {
            Button("common.delete", role: .destructive) { deleting = host }
        }
    }

    @ViewBuilder private func menu(_ host: SshHost) -> some View {
        Button { connect(host, onServer: false) } label: { Label("common.connect", systemImage: "terminal") }
        if desktop && !sessions.open.isEmpty {
            Button { connectInSplit(host) } label: { Label("hosts.menu.connect_split", systemImage: "rectangle.split.2x1") }
        }
        // Recorded on this device (asciicast), to share or save afterwards
        // (the host's setting may already record every session).
        if !isStrict(host) && host.settings.recordSessions != true {
            Button { sessions.openLocal(host, record: true) } label: {
                Label("hosts.menu.connect_recorded", systemImage: "record.circle")
            }
        }
        // Telnet hosts: no server sessions, SFTP or tunnels (SSH only).
        if canOpenOnServer(host) && !host.isTelnet {
            Button { connect(host, onServer: true) } label: { Label("hosts.menu.persistent", systemImage: "icloud") }
            // Recorded on the server, for its activity and download (the
            // host's setting may already record every session).
            if host.settings.recordSessions != true {
                Button { sessions.openOnServer(host, record: true) } label: {
                    Label("hosts.menu.persistent_recorded", systemImage: "record.circle")
                }
            }
        }
        if !host.isTelnet {
            Button { filesHost = host } label: { Label("common.files_sftp", systemImage: "folder") }
        }
        if !isStrict(host) && !host.isTelnet {
            Button { tunnelsHost = host } label: { Label("common.tunnels", systemImage: "arrow.left.arrow.right") }
        }
        Divider()
        if host.canEdit {
            Button { editing = HostEdit(host: host) } label: { Label("common.edit", systemImage: "pencil") }
        } else {
            // Use only: what it is, without its secrets.
            Button { viewing = host } label: { Label("hosts.menu.view", systemImage: "eye") }
        }
        Button { startSelection(host) } label: { Label("hosts.select", systemImage: "checkmark.circle") }
        if host.canEdit {
            Button { toggleFavorite(host) } label: {
                if host.favorite {
                    Label("hosts.menu.unfavorite", systemImage: "star.slash")
                } else {
                    Label("hosts.menu.favorite", systemImage: "star")
                }
            }
            Button { duplicate(host) } label: { Label("hosts.menu.duplicate", systemImage: "plus.square.on.square") }
        }
        Button {
            UIPasteboard.general.string = host.address
            flash(String(localized: "hosts.address_copied"))
        } label: {
            Label("hosts.menu.copy_address", systemImage: "doc.on.doc")
        }
        // Teams security: ask for a window when the host needs one; Admins set its access policy.
        if let a = accessBook.host(host.accountId, host.id), !a.allowed, a.pending == nil {
            Button { requestingAccess = host } label: { Label("access.menu.request", systemImage: "lock.badge.clock") }
        }
        if let v = account.vault(host.accountId, host.vaultId), v.canManage, v.kind != .personal, accessBook.isSupported(host.accountId) {
            Button { editingPolicy = PolicyTarget(vault: v, kind: "host", id: host.id, name: host.displayName) } label: {
                Label("access.menu.policy", systemImage: "checkmark.shield")
            }
        }
        // The authority that vouches for hosts: sign this one (0.8).
        if let v = account.vault(host.accountId, host.vaultId), v.canManage, !host.isTelnet, accessBook.hostCa(host.accountId) {
            Button { certifying = host } label: { Label("host_ca.menu", systemImage: "checkmark.seal") }
        }
        HostStatusMenuItem(host: host)
        // Through its private network: the server tests it (only when asked).
        HostNetworkTestMenuItem(host: host) { networkTesting = host }
        if desktop && host.canEdit { moveToGroupMenu(host) }
        // A vault whose team forbids revealing secrets keeps them: no moving or copying them out.
        if !account.list.isEmpty && !host.isUseOnly && account.gates(host.accountId, host.vaultId).reveal {
            let place = account.place(accountId: host.accountId, vaultId: host.vaultId)
            Menu {
                if host.canEdit {
                    Button { transferring = TransferRequest(hosts: [host], from: place, mode: .move) } label: {
                        Label("transfer.move_to", systemImage: "arrow.right.square")
                    }
                }
                if !host.isUseOnly {
                    Button { transferring = TransferRequest(hosts: [host], from: place, mode: .copy) } label: {
                        Label("transfer.copy_to", systemImage: "plus.square.on.square")
                    }
                }
            } label: {
                Label("transfer.menu", systemImage: "lock.shield")
            }
        }
        if host.canEdit {
            Divider()
            Button(role: .destructive) { deleting = host } label: { Label("common.delete", systemImage: "trash") }
        }
    }

    @ViewBuilder private func groupMenu(_ g: HostGroup) -> some View {
        let inside = hostsIn(g)
        Button { connectAll(inside, split: false) } label: {
            Label(String(localized: "hosts.group.connect_all \(inside.count)"), systemImage: "terminal")
        }
        .disabled(inside.isEmpty)
        if desktop {
            Button { connectAll(inside, split: true) } label: {
                Label("hosts.group.split_all", systemImage: "rectangle.split.2x2")
            }
            .disabled(inside.isEmpty)
        }
        if g.canEdit {
            Divider()
            Button { editedGroup = GroupEdit(group: g) } label: { Label("hosts.group.edit", systemImage: "pencil") }
        }
        if let v = account.vault(g.accountId, g.vaultId), v.canManage, v.kind != .personal, accessBook.isSupported(g.accountId) {
            Button { editingPolicy = PolicyTarget(vault: v, kind: "group", id: g.id, name: g.name) } label: {
                Label("access.menu.policy", systemImage: "checkmark.shield")
            }
        }
        if !account.list.isEmpty && g.canEdit {
            groupTransferMenu(g)
        }
        if g.canEdit {
            Divider()
            Button(role: .destructive) { deletingGroup = g } label: { Label("hosts.group.delete", systemImage: "trash") }
        }
    }

    /// Move or copy the group (with its hosts) to another vault or account.
    private func groupTransferMenu(_ g: HostGroup) -> some View {
        let place = account.place(accountId: g.accountId, vaultId: g.vaultId)
        let item = ItemRef(accountId: g.accountId, id: g.id)
        return Menu {
            Button { transferring = TransferRequest(items: [item], names: [g.name], from: place, mode: .move) } label: {
                Label("transfer.move_to", systemImage: "arrow.right.square")
            }
            Button { transferring = TransferRequest(items: [item], names: [g.name], from: place, mode: .copy) } label: {
                Label("transfer.copy_to", systemImage: "plus.square.on.square")
            }
        } label: {
            Label("transfer.menu", systemImage: "lock.shield")
        }
    }

    /// The hosts of a group and of the groups inside it, in list order.
    private func hostsIn(_ g: HostGroup) -> [SshHost] {
        var ids: Set<String> = [g.id]
        var pending = [g]
        while let next = pending.popLast() {
            for child in groups where child.parentId == next.id && child.accountId == g.accountId && !ids.contains(child.id) {
                ids.insert(child.id)
                pending.append(child)
            }
        }
        return hosts.filter { h in h.accountId == g.accountId && h.groupId.map { ids.contains($0) } == true }.sorted(by: listOrder)
    }

    /// "Connect to all": a tab to each host (`split`: side by side, up to
    /// four). Strict Use-only hosts open through their server.
    private func connectAll(_ chosen: [SshHost], split: Bool) {
        guard !chosen.isEmpty else { return }
        if chosen.count == 1 {
            connect(chosen[0], onServer: false)
            return
        }
        let strict = chosen.filter { isStrict($0) }
        sessions.openLocal(chosen.filter { !isStrict($0) }, split: split)
        strict.forEach { sessions.openOnServer($0) }
    }

    /// Connections and files of the host go through its server: Strict
    /// Use only, or Connect only, without a usable team certificate.
    private func isStrict(_ host: SshHost) -> Bool {
        host.accountId != nil && Sessions.onServer(host, strict: strictVault(host), teamCertificate: sessions.teamCertificateUsable(host))
    }

    private func strictVault(_ host: SshHost) -> Bool {
        host.isUseOnly && account.isStrict(accountId: host.accountId, vaultId: host.vaultId)
    }

    /// Desktop layout: the groups of the host's vault, the current one checked.
    private func moveToGroupMenu(_ host: SshHost) -> some View {
        let options = groups.filter { $0.accountId == host.accountId && $0.vaultId == host.vaultId }
        return Menu {
            Button { move([host], to: nil) } label: {
                if !hasGroup(host) {
                    Label("host_editor.no_group", systemImage: "checkmark")
                } else {
                    Text("host_editor.no_group")
                }
            }
            ForEach(options, id: \.key) { g in
                Button { move([host], to: g.id) } label: {
                    if host.groupId == g.id {
                        Label(g.name, systemImage: "checkmark")
                    } else {
                        Text(verbatim: g.name)
                    }
                }
            }
        } label: {
            Label("hosts.select.move", systemImage: "folder")
        }
    }

    /// Desktop layout: the terminal opens next to the one on screen.
    private func connectInSplit(_ host: SshHost) {
        sessions.splitOnNextOpen = true
        connect(host, onServer: false)
    }

    private func connect(_ host: SshHost, onServer: Bool) {
        if onServer {
            sessions.openOnServer(host)
        } else {
            sessions.connect(host, strict: strictVault(host))
        }
    }

    /// Files over SFTP: from the phone, or from the server for Strict
    /// Use-only hosts.
    private func filesSource(_ host: SshHost) -> FileBrowser.Source {
        isStrict(host) ? .server(hostId: host.id, accountId: host.accountId) : .connect(hostId: host.id, accountId: host.accountId)
    }

    /// Demo mode (screenshots): the files or the editor of a host open by
    /// themselves (DemoDirector).
    private func openDemoScene() {
        guard isRoot, let scene = DemoDirector.hostsScene(model.core) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            if scene.files {
                filesHost = scene.host
            } else {
                editing = HostEdit(host: scene.host)
            }
        }
    }

    private func load() {
        do {
            hosts = try model.core.listHosts(filter: account.hostFilter)
            groups = try model.core.listGroups(filter: account.hostFilter)
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            // The network of each host (its own or its groups'): "via Office" on the rows.
            NetworkBook.shared.index(core: model.core, hosts: hosts, groups: groups)
        } catch {
            show(error)
        }
        if case .group(let key) = chip, !groups.contains(where: { $0.key == key }) { chip = .all }
        guard isRoot else { return }
        let core = model.core
        let device = ItemFilter(accountIds: [], vaultIds: nil, includeDevice: true)
        deviceItems = !account.scoped.isEmpty && !((try? core.listHosts(filter: device)) ?? []).isEmpty
        guard shortcuts else { return }
        let f = account.itemFilter
        counts = [
            .keychain: (try? core.listKeys(filter: f).count) ?? 0,
            .portForwarding: (try? core.listForwards(hostId: nil, filter: f).count) ?? 0,
            .snippets: (try? core.listSnippets(filter: f).count) ?? 0,
            .knownHosts: (try? core.listKnownHosts(filter: f).count) ?? 0,
        ]
    }

    private func show(_ error: Error) {
        notice = Notice(title: String(localized: "common.error"), message: userMessage(error))
    }

    private func save(_ host: SshHost) {
        do {
            _ = try model.core.saveHost(host: host, password: .keep)
            load()
            account.sync()
        } catch {
            show(error)
        }
    }

    private func toggleFavorite(_ host: SshHost) {
        var h = host
        h.favorite.toggle()
        save(h)
    }

    /// A copy next to it (same account and vault; the password stays with
    /// the original).
    private func duplicate(_ host: SshHost) {
        var h = host
        h.id = ""
        h.label = String(localized: "hosts.copy_label \(host.label)")
        h.favorite = false
        save(h)
    }

    private func delete(_ host: SshHost) {
        do {
            try model.core.deleteHost(id: host.id, accountId: host.accountId)
            load()
            account.sync()
        } catch {
            show(error)
        }
    }
}

// MARK: - Desktop layout

private extension HostsView {
    /// The grid, and the host editor on its right while it is open (over
    /// the whole grid when the window is narrow).
    var desktopContent: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let beside = width >= 720
            let panel = beside ? min(420, width * 0.45) : width
            ZStack(alignment: .trailing) {
                hostGrid
                    .padding(.trailing, beside && editing != nil ? panel : 0)
                if let e = editing {
                    HStack(spacing: 0) {
                        Divider()
                        HostEditor(original: e.host, initialGroup: targetGroup?.id ?? groupId, initialPlace: newPlace,
                                   onConnect: { saved in connect(saved, onServer: false) },
                                   onClose: {
                                       editing = nil
                                       load()
                                   })
                    }
                    .frame(width: panel)
                    .id(e.id)
                    .transition(.move(edge: .trailing))
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: editing?.id)
        .background(HostsKeyboard(active: keysActive, newHost: newHostShortcut,
                                  find: covered ? nil : { searchFocused = true }, onKey: handleKey))
    }

    var hostGrid: some View {
        GeometryReader { geo in
            let width = geo.size.width
            // Cards of at least 270 points, 12 apart, 20 from the edges.
            let columns = max(1, Int((width - 40 + 12) / (270 + 12)))
            VStack(spacing: 0) {
                gridHeader(narrow: width < 760)
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        gridBody(columns: columns).padding(20)
                    }
                    .onChange(of: cursor) { key in
                        if let key { withAnimation { proxy.scrollTo(key) } }
                    }
                }
                if selecting {
                    Divider()
                    HStack { selectionActions }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                }
            }
            .onAppear { gridColumns = columns }
            .onChange(of: columns) { gridColumns = $0 }
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
    }

    /// Title and count, the search and the buttons, and the group chips.
    func gridHeader(narrow: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(selecting ? selectionTitle : String(localized: "nav.hosts"))
                        .font(.title2.weight(.bold))
                        .lineLimit(1)
                    Text("desktop.hosts.subtitle \(hosts.count)")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if !narrow { searchField.frame(maxWidth: 280) }
                headerButtons(narrow: narrow)
            }
            if narrow { searchField }
            if !searching && !selecting && !hosts.isEmpty { chipBar }
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    var searchField: some View {
        // Return goes to the first result (Return again connects).
        DesktopSearchField(prompt: String(localized: "desktop.hosts.search"), text: $query, focused: $searchFocused) {
            if let target = quickTarget {
                quickConnect(target)
            } else {
                cursor = gridSections.first?.hosts.first?.key
            }
            searchFocused = false
        }
    }

    @ViewBuilder func headerButtons(narrow: Bool) -> some View {
        if selecting {
            Button { toggleSelectAll() } label: { HeaderButtonLabel(title: selectAllTitle, symbol: "checklist") }
                .buttonStyle(.plain)
            Button { endSelection() } label: { HeaderButtonLabel(title: String(localized: "common.done"), symbol: "checkmark", prominent: true) }
                .buttonStyle(.plain)
        } else {
            if account.syncing {
                ProgressView().frame(width: 34, height: 34)
            } else if account.list.contains(where: { $0.status == .active }) {
                Button { account.sync() } label: {
                    HeaderButtonLabel(title: String(localized: "settings.sync"), symbol: "arrow.triangle.2.circlepath", iconOnly: true)
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
            }
            if !hosts.isEmpty {
                Button { startSelection(nil) } label: {
                    HeaderButtonLabel(title: String(localized: "hosts.select"), symbol: "checkmark.circle", iconOnly: true)
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
            }
            Menu {
                Button { importingConfig = true } label: { Label("vault.import.hosts", systemImage: "doc.text") }
                Button { importingKey = true } label: { Label("keychain.import.title", systemImage: "doc.on.clipboard") }
                Button { exporting = true } label: { Label("vault.export", systemImage: "square.and.arrow.up") }
                Divider()
                Button { generatingKey = true } label: { Label("vault.new_key", systemImage: "key") }
            } label: {
                HeaderButtonLabel(title: String(localized: "vault.import"), symbol: "square.and.arrow.down", iconOnly: narrow)
            }
            .hoverEffect(.highlight)
            Button(action: newGroup) {
                HeaderButtonLabel(title: String(localized: "desktop.hosts.group"), symbol: "folder.badge.plus", iconOnly: narrow)
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            Button { editing = HostEdit(host: nil) } label: {
                HeaderButtonLabel(title: String(localized: "common.new_host"), symbol: "plus", prominent: true)
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
        }
    }

    /// All, Favorites, each group and No group, with how many hosts.
    var chipBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                FilterChip(title: String(localized: "vaults.filter.all"), count: hosts.count, selected: chip == .all) { chip = .all }
                let favorites = hosts.filter(\.favorite).count
                if favorites > 0 {
                    FilterChip(title: String(localized: "desktop.hosts.favorites"), count: favorites, symbol: "star",
                               selected: chip == .favorites) { chip = .favorites }
                }
                ForEach(groupTree) { node in
                    FilterChip(title: node.title, count: totalIn(node.group), symbol: "folder",
                               tint: hexColor(node.group.color) ?? .accentColor,
                               selected: chip == .group(node.group.key)) { chip = .group(node.group.key) }
                }
                let loose = hosts.filter { !hasGroup($0) }.count
                if !groups.isEmpty && loose > 0 {
                    FilterChip(title: String(localized: "host_editor.no_group"), count: loose, selected: chip == .noGroup) { chip = .noGroup }
                }
            }
        }
    }

    func gridBody(columns: Int) -> some View {
        let layout = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: columns)
        return LazyVStack(alignment: .leading, spacing: 22) {
            if !searching && !selecting { gridNotices }
            if hosts.isEmpty && groups.isEmpty && !searching { emptyState }
            if let target = quickTarget {
                quickConnectRow(target)
                    .buttonStyle(.plain)
                    .padding(12)
                    .frame(maxWidth: 520, alignment: .leading)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if searching && visible.isEmpty {
                Text("hosts.search.no_results \(query)")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 40)
            }
            ForEach(gridSections) { section in
                VStack(alignment: .leading, spacing: 10) {
                    gridSectionHeader(section)
                    if section.hosts.isEmpty {
                        Text("desktop.hosts.group_empty").font(.subheadline).foregroundColor(.secondary)
                    } else {
                        LazyVGrid(columns: layout, alignment: .leading, spacing: 12) {
                            ForEach(section.hosts, id: \.key) { host in
                                hostCard(host).id(host.key)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder func gridSectionHeader(_ section: HostGridSection) -> some View {
        if let g = section.group {
            GridGroupHeader(title: section.title, count: section.hosts.count, color: hexColor(g.color) ?? .accentColor,
                            account: account.showsAccountBadges ? account.account(g.accountId) : nil,
                            vault: account.showsVaults ? account.vault(g.accountId, g.vaultId) : nil,
                            showsMenu: true) {
                groupMenu(g)
            }
        } else if !section.title.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: section.symbol).foregroundColor(.secondary)
                Text(verbatim: section.title).font(.headline)
                Text("hosts.group.count \(section.hosts.count)").font(.caption).foregroundColor(.secondary)
            }
        }
    }

    func hostCard(_ host: SshHost) -> some View {
        HostCard(host: host, highlighted: cursor == host.key, selecting: selecting, selected: selection.contains(host.key),
                 account: account.showsAccountBadges ? account.account(host.accountId) : nil,
                 vault: account.showsVaults ? account.vault(host.accountId, host.vaultId) : nil,
                 showVault: account.showsVaults || (host.accountId == nil && !account.scoped.isEmpty),
                 connected: connectedKeys.contains(host.key), onTag: { query = $0 },
                 onTap: { tapCard(host) }) {
            menu(host)
        }
    }

    /// Connects (and it stays highlighted), or selects while selecting.
    func tapCard(_ host: SshHost) {
        // ⌘-click selects it (and starts selecting), like the desktop.
        if !selecting && commandHeld {
            startSelection(host)
            return
        }
        if selecting {
            if selection.contains(host.key) { selection.remove(host.key) } else { selection.insert(host.key) }
        } else {
            cursor = host.key
            connect(host, onServer: false)
        }
    }

    /// "Sign in again" and the running server sessions, as cards.
    @ViewBuilder var gridNotices: some View {
        let card = RoundedRectangle(cornerRadius: 12, style: .continuous)
        if let pending = account.scoped.first(where: { $0.status == .needsSignIn || $0.status == .unverified }) {
            signInAgainBanner(pending)
                .buttonStyle(.plain)
                .padding(12)
                .background(Color(.secondarySystemGroupedBackground), in: card)
        }
        ForEach(syncProblems, id: \.account.id) { p in
            syncErrorBanner(p.account, p.message)
                .buttonStyle(.plain)
                .padding(12)
                .background(Color(.secondarySystemGroupedBackground), in: card)
        }
        if !sessions.onServer.isEmpty {
            serverNotice
                .buttonStyle(.plain)
                .padding(12)
                .background(Color(.secondarySystemGroupedBackground), in: card)
        }
        if !accessBook.team2faAll.isEmpty {
            Team2faBanner { twoFactorFor = accessBook.team2faAll.first?.account }
        }
        if E2eeBook.shared.anySupported {
            E2eeHomeBanners()
        }
    }

    /// The sections of the grid: the results of the search, the favorites,
    /// or each group (in tree order) and the hosts without one.
    var gridSections: [HostGridSection] {
        if searching {
            let list = visible
            return list.isEmpty ? [] : [HostGridSection(id: "results", title: String(localized: "hosts.results"),
                                                       symbol: "magnifyingglass", group: nil, hosts: list)]
        }
        let all = hosts.sorted(by: listOrder)
        if chip == .favorites {
            let favorites = all.filter(\.favorite)
            return favorites.isEmpty ? [] : [HostGridSection(id: "favorites", title: String(localized: "desktop.hosts.favorites"),
                                                            symbol: "star", group: nil, hosts: favorites)]
        }
        var out: [HostGridSection] = []
        if chip != .noGroup {
            var nodes = groupTree
            if case .group(let key) = chip {
                let inside = groupAndDescendants(key)
                nodes = nodes.filter { inside.contains($0.group.key) }
            }
            for node in nodes {
                let g = node.group
                let mine = all.filter { $0.groupId == g.id && $0.accountId == g.accountId }
                // An empty group shows only when it is the chosen one.
                if !mine.isEmpty || chip == .group(g.key) {
                    out.append(HostGridSection(id: g.key, title: node.title, symbol: "folder", group: g, hosts: mine))
                }
            }
        }
        if chip == .all || chip == .noGroup {
            let loose = all.filter { !hasGroup($0) }
            if !loose.isEmpty {
                // Without any group, no title at all.
                out.append(HostGridSection(id: "no-group", title: groups.isEmpty ? "" : String(localized: "host_editor.no_group"),
                                           symbol: "tray", group: nil, hosts: loose))
            }
        }
        return out
    }

    /// The groups, each one after its parent ("Parent › Child").
    var groupTree: [GroupNode] {
        var out: [GroupNode] = []
        var seen: Set<String> = []
        func visit(_ g: HostGroup, _ prefix: String) {
            guard seen.insert(g.key).inserted else { return }
            let title = prefix.isEmpty ? g.name : "\(prefix) › \(g.name)"
            out.append(GroupNode(group: g, title: title))
            for child in groups where child.parentId == g.id && child.accountId == g.accountId {
                visit(child, title)
            }
        }
        for g in groups where g.parentId == nil || !groups.contains(where: { $0.id == g.parentId && $0.accountId == g.accountId }) {
            visit(g, "")
        }
        return out
    }

    /// A group and the groups inside it (by `HostGroup.key`).
    func groupAndDescendants(_ key: String) -> Set<String> {
        guard let root = groups.first(where: { $0.key == key }) else { return [] }
        var out: Set<String> = [root.key]
        var pending = [root]
        while let g = pending.popLast() {
            for child in groups where child.parentId == g.id && child.accountId == g.accountId && !out.contains(child.key) {
                out.insert(child.key)
                pending.append(child)
            }
        }
        return out
    }
}

/// The chip chosen above the hosts grid.
private enum HostChip: Hashable {
    case all, favorites, noGroup
    /// A group (by `HostGroup.key`) and the ones inside it.
    case group(String)
}

/// A group of cards in the grid.
private struct HostGridSection: Identifiable {
    let id: String
    let title: String
    let symbol: String
    let group: HostGroup?
    let hosts: [SshHost]
}

/// A group with its path, in tree order.
private struct GroupNode: Identifiable {
    let group: HostGroup
    let title: String
    var id: String { group.key }
}

/// Hosts picked in the list (to run a snippet on them).
private struct HostBatch: Identifiable {
    let id = UUID()
    let hosts: [SshHost]
}

/// A snippet to run on the hosts picked in the list.
private struct SnippetRun: Identifiable {
    let id = UUID()
    let snippet: Snippet
    let hosts: [SshHost]
}

struct HostEdit: Identifiable {
    let id = UUID()
    let host: SshHost?
}

private struct GroupEdit: Identifiable {
    let id = UUID()
    let group: HostGroup
}

/// An account to sign in again (sheet).
private struct ResumeItem: Identifiable {
    let account: AccountInfo
    var id: String { account.id }
}

/// Hosts of one account (or all of them) in the list.
private struct HostSection: Identifiable {
    let id: String
    let title: String
    let hosts: [SshHost]
}

/// Title and text of an alert.
private struct Notice {
    let title: String
    let message: String
}

/// A section of the vault as a tile (like the lists of Reminders).
private struct VaultTile: View {
    let section: VaultSection
    let count: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                Image(systemName: section.icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 32, height: 32)
                    .background(section.tint, in: Circle())
                Spacer(minLength: 0)
                if let count {
                    Text(verbatim: "\(count)").font(.title2.weight(.bold)).foregroundColor(.primary)
                }
            }
            Text(section.title)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// A group: folder, name and how many hosts it has.
private struct GroupRow: View {
    let group: HostGroup
    let total: Int
    var account: AccountInfo? = nil
    var vault: VaultInfo? = nil

    var body: some View {
        let tint = hexColor(group.color) ?? Color.accentColor
        HStack(spacing: 14) {
            Image(systemName: "folder.fill")
                .font(.system(size: 18))
                .foregroundColor(tint)
                .frame(width: 42, height: 42)
                .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(group.name).font(.headline).lineLimit(1)
                HStack(spacing: 6) {
                    Text("hosts.group.count \(total)").font(.subheadline).foregroundColor(.secondary)
                    if let vault { VaultChip(vault: vault) }
                }
            }
            Spacer(minLength: 0)
            if let account { AccountAvatar(account: account, size: 20) }
        }
        .padding(.vertical, 2)
    }
}

/// A host: avatar, name, "ssh, user", its vault and its tags. Tapping it
/// connects (while selecting, it selects it).
/// An account to open a screen for.
struct AccountRef: Identifiable { let id: String }

/// A host, group or vault whose access policy is being edited.
struct PolicyTarget: Identifiable {
    let vault: VaultInfo
    let kind: String
    let id: String
    let name: String
}

private struct HostRow: View {
    let host: SshHost
    var selecting = false
    /// Several accounts on screen: the host's account.
    var account: AccountInfo? = nil
    /// Several vaults on screen: the host's vault.
    var vault: VaultInfo? = nil
    /// Show the vault chip (or "This device").
    var showVault = false
    /// A terminal to it is open: a green dot on its icon.
    var connected = false
    /// A tag was tapped (to filter the list by it).
    var onTag: ((String) -> Void)? = nil
    let onConnect: () -> Void

    var body: some View {
        if selecting {
            content
        } else {
            Button(action: onConnect) { content }
                .buttonStyle(.plain)
                .accessibilityIdentifier("host-\(host.label)")
        }
    }

    /// Teams security chips: the access window, Recorded, Connect only.
    private var hasAccessChips: Bool {
        AccessBook.shared.window(host.accountId, host.id) != nil || host.access == .connectOnly
            || AccessBook.shared.host(host.accountId, host.id)?.recordRequired == true
    }

    private var content: some View {
        HStack(spacing: 14) {
            HostIcon(host: host, size: 42)
                .overlay(alignment: .bottomTrailing) { if connected { ConnectedDot() } }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(host.displayName)
                        .font(.headline)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if host.favorite { Image(systemName: "star.fill").font(.caption2).foregroundColor(Brand.amber) }
                    if host.isUseOnly {
                        Image(systemName: "lock.fill").font(.caption2).foregroundColor(Brand.amber)
                            .accessibilityLabel(Text("vaults.use_only_badge"))
                    }
                    if host.isTelnet { TelnetBadge() }
                    HostStatusDot(host: host, showsLatency: true)
                }
                Text(hostSubtitle(host)).font(.subheadline).foregroundColor(.secondary).lineLimit(1)
                if !host.tags.isEmpty || showVault || host.isUseOnly || NetworkBook.shared.network(of: host) != nil || hasAccessChips {
                    HStack(spacing: 4) {
                        if hasAccessChips { HostAccessChips(host: host) }
                        NetworkViaChip(host: host)
                        if showVault && (vault != nil || host.accountId == nil) { VaultChip(vault: vault) }
                        if host.access == .useOnly { UseOnlyBadge() }
                        ForEach(Array(host.tags.prefix(3).enumerated()), id: \.offset) { _, tag in
                            TappableTag(text: tag, onTap: onTag)
                        }
                        if host.tags.count > 3 { TagChip(text: "+\(host.tags.count - 3)") }
                    }
                }
            }
            Spacer(minLength: 0)
            if let account { AccountAvatar(account: account, size: 20) }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

/// "A terminal to this host is open": a green dot on the corner of its icon.
struct ConnectedDot: View {
    var body: some View {
        Circle()
            .fill(Brand.green)
            .frame(width: 11, height: 11)
            .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
            .offset(x: 3, y: 3)
            .accessibilityLabel(Text("hosts.connected"))
    }
}

/// A tag that filters the list by it when tapped (over the row's own tap).
struct TappableTag: View {
    let text: String
    let onTap: ((String) -> Void)?

    var body: some View {
        if let onTap {
            TagChip(text: text)
                .contentShape(Rectangle())
                .highPriorityGesture(TapGesture().onEnded { onTap(text) })
                .accessibilityAddTraits(.isButton)
                .accessibilityHint(Text("hosts.tag.filter_hint"))
        } else {
            TagChip(text: text)
        }
    }
}

/// Name of a group (new or existing).
private struct GroupEditor: View {
    let original: HostGroup
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var account: Accounts
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var color: String?
    @State private var place: ItemPlace = .device
    @State private var error: String?
    /// Defaults for its hosts, and the credentials they can use.
    @State private var defaults = HostSettings()
    @State private var identities: [SshIdentity] = []
    @State private var keys: [SshKey] = []
    /// The groups of its vault (the network its parents give).
    @State private var groups: [HostGroup] = []
    /// UDP ports for Mosh, as they are typed.
    @State private var moshPorts = ""

    private var moshPortsWrong: Bool {
        !moshPorts.trimmingCharacters(in: .whitespaces).isEmpty && TermoakKit.moshPorts(text: moshPorts) == nil
    }
    private var parentDefaults: HostSettings {
        HostSettings.inherited(groupId: original.parentId, groups: groups)
    }

    /// A new top-level group: choose its vault.
    private var choosesPlace: Bool {
        original.id.isEmpty && original.parentId == nil && account.places.count > 1
    }

    var body: some View {
        NavigationView {
            Form {
                TextField("hosts.group.name", text: $name)
                if choosesPlace { PlacePicker(place: $place) }
                Section { GroupColorPicker(color: $color) }
                GroupDefaultsSection(settings: $defaults, identities: identities, keys: keys)
                MoshFields(mosh: $defaults.mosh, ports: $moshPorts, inherited: parentDefaults.mosh == true,
                           inheritedPorts: parentDefaults.moshPorts, error: moshPortsWrong ? String(localized: "mosh.error.ports") : nil)
                // Private network (0.7) for the hosts inside: `nil` inherits the parent group's (or direct).
                // Not where the team forbids private networks.
                if account.gates(place.accountId, place.vaultId).networks || defaults.networkId != nil {
                    NetworkPickerSection(accountId: place.accountId, vaultId: place.vaultId, groupId: original.parentId,
                                         groups: groups, networkId: $defaults.networkId, forGroup: true)
                }
                // Teams security: "Team certificate" for the hosts inside.
                if let a = place.accountId, AccessBook.shared.isSupported(a) || defaults.auth != nil {
                    Section {
                        AuthPicker(auth: $defaults.auth,
                                   inherited: AccessRules.effectiveAuth(own: nil, groupId: original.parentId, groups: groups
                                       .filter { $0.accountId == a && $0.vaultId == place.vaultId }
                                       .map { GroupAuthLink(id: $0.id, name: $0.name, parentId: $0.parentId, auth: $0.settings.auth) }),
                                   certificates: account.gates(a, place.vaultId).certificates)
                    } footer: { Text("auth_field.group_hint") }
                }
                if let error { Text(error).foregroundColor(Brand.red) }
            }
            .navigationTitle(original.id.isEmpty ? String(localized: "hosts.group.new") : String(localized: "hosts.group.edit"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("common.cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("common.save") {
                        var g = original
                        g.name = name.trimmingCharacters(in: .whitespaces)
                        g.color = color
                        g.settings = defaults
                        g.settings.moshPorts = TermoakKit.moshPorts(text: moshPorts)
                        if choosesPlace {
                            g.accountId = place.accountId
                            g.vaultId = place.vaultId
                            g.syncMode = place.accountId == nil && !account.list.isEmpty ? .deviceOnly : nil
                        }
                        do {
                            _ = try model.core.saveGroup(group: g)
                            if choosesPlace { account.rememberPlace(place) }
                            account.sync()
                            dismiss()
                        } catch {
                            self.error = userMessage(error)
                        }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || moshPortsWrong)
                }
            }
        }
        .onAppear {
            name = original.name
            moshPorts = original.settings.moshPorts ?? ""
            color = original.color
            defaults = original.settings
            place = account.place(accountId: original.accountId, vaultId: original.vaultId)
            loadCredentials()
        }
        .onChange(of: place) { _ in loadCredentials() }
    }

    /// The identities and keys of the group's vault and of This device (a
    /// reference never leaves its vault); one that no longer fits is dropped.
    private func loadCredentials() {
        let p = place
        let filter = ItemFilter(accountIds: p.accountId.map { [$0] } ?? [], vaultIds: nil, includeDevice: true)
        func usable(_ accountId: String?, _ vaultId: String?) -> Bool {
            accountId == nil || (accountId == p.accountId && vaultId == p.vaultId)
        }
        identities = ((try? model.core.listIdentities(filter: filter)) ?? []).filter { usable($0.accountId, $0.vaultId) }
        keys = ((try? model.core.listKeys(filter: filter)) ?? []).filter { usable($0.accountId, $0.vaultId) }
        groups = ((try? model.core.listGroups(filter: filter)) ?? []).filter { $0.id != original.id }
        // This device can't use networks.
        if p.accountId == nil { defaults.networkId = nil }
        if let i = defaults.identityId, !identities.contains(where: { $0.id == i }) { defaults.identityId = nil }
        if let k = defaults.keyId, !keys.contains(where: { $0.id == k }) { defaults.keyId = nil }
    }
}

/// A group's colour: none (the accent colour) or one of the hosts' palette.
private struct GroupColorPicker: View {
    @Binding var color: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("host_editor.color")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 30, maximum: 40), spacing: 8)], alignment: .leading, spacing: 8) {
                Button { color = nil } label: {
                    Circle()
                        .strokeBorder(Color.secondary.opacity(0.6), style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                        .frame(width: 24, height: 24)
                        .padding(3)
                        .overlay(Circle().stroke(color == nil ? Color.accentColor : .clear, lineWidth: 2))
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("hosts.group.color.none"))
                .accessibilityAddTraits(color == nil ? .isSelected : [])
                ForEach(Array(hostPalette.enumerated()), id: \.offset) { i, value in
                    swatch(i, hexString(value))
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func swatch(_ i: Int, _ hex: String) -> some View {
        let selected = sameColor(color, hex)
        return Button { color = hex } label: {
            Circle()
                .fill(hexColor(hex) ?? .accentColor)
                .frame(width: 24, height: 24)
                .padding(3)
                .overlay(Circle().stroke(selected ? Color.primary : .clear, lineWidth: 2))
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text("host_editor.color.option \(i + 1)"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Host picked to open a sheet (SFTP, tunnels).
struct SelectedHost: Identifiable {
    let host: SshHost
    var id: String { host.key }
}

/// Hardware keyboard in the hosts list: the keys of `KeyCatcher` (not while
/// searching: it is inside `.searchable`) and ⌘N.
private struct HostsKeyboard: View {
    let active: Bool
    let newHost: (() -> Void)?
    /// ⌘F: to the search field (desktop layout).
    let find: (() -> Void)?
    let onKey: (NavKey, ModifierKeys) -> Bool
    @Environment(\.isSearching) private var isSearching

    var body: some View {
        ZStack {
            KeyCatcher(active: active && !isSearching, onKey: onKey)
                .frame(width: 0, height: 0)
            if let newHost {
                ShortcutLayer {
                    ShortcutButton(title: String(localized: "common.new_host"), key: "n", action: newHost)
                    if let find {
                        ShortcutButton(title: String(localized: "shortcut.find"), key: "f", action: find)
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }
}
