import TermoakKit
import SwiftTerm
import SwiftUI
import UIKit

/// Open terminals in full screen, with tabs. On an iPad with room (regular
/// width) several of them can be side by side (`PaneArea`); in a narrow
/// window only the focused one is shown. In the desktop layout it is the
/// content of a terminal tab (`desktop`): the tabs are the window's and the
/// bar is the desktop app's toolbar.
struct TerminalScreenView: View {
    var desktop: DesktopTerminalContext? = nil
    @EnvironmentObject private var sessions: Sessions
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.horizontalSizeClass) private var sizeClass

    /// 4 panes on an iPad with room, 2 on an iPhone Plus/Pro Max in
    /// landscape in the desktop layout, none otherwise.
    private var paneLimit: Int {
        PaneLayout.paneLimit(pad: UIDevice.current.userInterfaceIdiom == .pad, regularWidth: sizeClass == .regular,
                             desktopLayout: desktop != nil)
    }

    var body: some View {
        Group {
            if let session = sessions.current {
                // Not rebuilt when the focus changes: the panes stay where they are.
                TerminalContent(session: session, desktop: desktop)
                    .onAppear { UIApplication.shared.isIdleTimerDisabled = settings.keepScreenOn }
                    .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
            } else {
                Color.clear.onAppear { sessions.showing = false }
            }
        }
        .onAppear { sessions.paneLimit = paneLimit }
        .onChange(of: paneLimit) { sessions.paneLimit = $0 }
    }
}

/// What the desktop layout gives the terminal it shows in a tab.
struct DesktopTerminalContext {
    /// A sheet of the window covers the terminal (its shortcuts go off).
    var covered = false
    /// ⌃⌘H: the Home tab.
    let onHome: () -> Void
    /// ⌘,: Settings, in the Home tab.
    let onSettings: () -> Void
    /// ⌘T / ⌘K: the window's quick connect.
    let onQuickConnect: () -> Void
}

private struct TerminalContent: View {
    @ObservedObject var session: TerminalSession
    let desktop: DesktopTerminalContext?
    @EnvironmentObject private var sessions: Sessions
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var account: Accounts
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var terminating = false
    /// People in the shared session.
    @State private var showingPeople = false
    /// Invitations (share sheet).
    @State private var sharing = false
    /// Who typed in this server session (owner).
    @State private var showingActivity = false
    @State private var customizing = false
    @State private var filling: SnippetChoice?
    @State private var showingFiles = false
    @State private var tunnelsHost: SshHost?
    @State private var monitorOpen = false
    @State private var opsOpen = false
    /// A listening port of the host: the tunnels open with the one to it.
    @State private var tunnelPort: ListeningPort?
    /// What the server of the host's account can do.
    @ObservedObject private var serverBook = E2eeBook.shared
    /// Teams security: the team certificates of this connection.
    @State private var certificatesOf: SshHost?

    /// The host of this terminal (from the stores).
    private var hostRecord: SshHost? {
        session.hostId.flatMap { try? model.core.getHost(id: $0, accountId: session.accountId) }
    }

    /// The monitor and the operations of the host (server 0.8).
    private var opsApi: HostOpsApi? {
        guard !session.isTelnet, account.list.contains(where: { $0.id == session.accountId && $0.status == .active }) else { return nil }
        return HostOpsApi.of(hostRecord, core: model.core)
    }

    /// Writes a command of the operations panel in the terminal; it is not
    /// run: something else may be running there.
    private func typeOpsCommand(_ command: String) {
        opsOpen = false
        session.typeAiCommand(command, replacing: nil)
        session.showFlash(String(localized: "ops.docker.shell_ready"))
    }

    /// The host's team allows the AI (always without a team policy).
    private var aiAllowed: Bool {
        guard let h = hostRecord else { return true }
        return account.gates(h.accountId, h.vaultId).ai
    }

    /// A host that uses team certificates (its connection details show them).
    private var teamCertificateHost: SshHost? {
        guard let h = hostRecord, AccessBook.shared.isSupported(h.accountId), sessions.teamCertificateUsable(h) else { return nil }
        return h
    }
    /// Height of the keyboard with the bar: the panel takes the same (no jumps).
    @AppStorage("alto_teclado") private var keyboardHeight: Double = 320
    /// Rightward drag of the copilot (to close it).
    @State private var copilotDrag: CGFloat = 0
    /// The keyboard on screen came up with the phone copilot open (its box
    /// or a sheet opened from it), not for the terminal.
    @State private var copilotKeyboard = false
    /// ⌘F: the find bar.
    @State private var finding = false
    /// ⌘K / ⌘T: connect to a host in a new tab.
    @State private var quickConnect = false
    /// ⌘,: the settings in a sheet.
    @State private var showingSettings = false
    /// ⌘/ or the menu: the keyboard shortcuts.
    @State private var showingShortcuts = false
    /// "Disconnect all" from the menu, asking first.
    @State private var closingAll = false
    /// The tab being renamed.
    @State private var renaming: TerminalSession?
    /// The recording of this terminal, being shared or saved to Files.
    @State private var sharingRecording: RecordingFileItem?

    /// On a tablet (or a big phone in landscape) the panel goes on the side.
    private var side: Bool { sizeClass == .regular }
    /// In a tab of the desktop layout.
    private var embedded: Bool { desktop != nil }
    private var theme: TerminalTheme { session.theme }
    /// The keyboard goes over the terminal instead of shrinking it: on a
    /// phone, while the copilot covers it (and until the copilot's keyboard
    /// has gone, so closing it does not resize the terminal twice).
    private var keyboardOverTerminal: Bool { !side && (sessions.copilotOpen || copilotKeyboard) }

    var body: some View {
        ZStack {
            terminalArea
                // The terminal makes room for its own keyboard (it gets fewer
                // rows); the phone copilot's keyboard goes over it instead:
                // the terminal keeps its size (no resize sent to the server,
                // nothing reflowed) and only the copilot moves up.
                .ignoresSafeArea(.keyboard, edges: keyboardOverTerminal ? .bottom : [])
            if sessions.copilotOpen && !side {
                Color.black.opacity(0.4)
                    .ignoresSafeArea()
                    .onTapGesture { sessions.copilotOpen = false }
                    .transition(.opacity)
            }
            // Laid out above the keyboard, so its box to write in is never under it.
            phoneCopilot
            // Teams security: "Approval needed" / "Waiting for approval" instead of the error; it connects by itself.
            if let need = session.accessNeed, case .closed = session.state {
                Color.black.opacity(0.35).ignoresSafeArea()
                TerminalAccessCard(accountId: session.accountId, hostId: session.hostId, hostLabel: session.label, need: need) {
                    sessions.close(session.id)
                }
                .environmentObject(model)
            } else if let need = session.e2eeNeed, case .closed = session.state {
                // An end-to-end encrypted host: Unlock here, or send its credentials for this server session.
                Color.black.opacity(0.35).ignoresSafeArea()
                TerminalE2eeCard(session: session, need: need) { sessions.close(session.id) }
                    .environmentObject(model)
            }
        }
        .background(theme.backgroundColor.ignoresSafeArea())
        .background((sessions.quickPanelOpen && !side ? theme.barColor : theme.backgroundColor).ignoresSafeArea())
        // The desktop layout shows them over the whole window.
        .overlay(alignment: .top) { if !embedded { ShareToasts(notices: sessions.notices) } }
        .background(SplitShortcuts(enabled: shortcutsEnabled))
        .background(TerminalShortcuts(session: session, enabled: shortcutsEnabled,
                                      onQuickConnect: desktop?.onQuickConnect ?? { quickConnect = true },
                                      onFind: { finding = true },
                                      onSettings: desktop?.onSettings ?? { showingSettings = true },
                                      onHome: desktop?.onHome,
                                      onShortcuts: { showingShortcuts = true }))
        .modifier(TerminalColorScheme(light: theme.isLight, embedded: embedded))
        .modifier(TerminalExtraSheets(showingShortcuts: $showingShortcuts, closingAll: $closingAll, renaming: $renaming))
        .animation(.easeOut(duration: 0.2), value: sessions.quickPanelOpen)
        .animation(.easeOut(duration: 0.2), value: settings.sidePanel)
        .animation(.easeOut(duration: 0.22), value: sessions.copilotOpen)
        .sheet(item: $session.prompt) { p in
            AuthPromptView(prompt: p) { session.prompt = nil }.interactiveDismissDisabled()
        }
        .sheet(isPresented: $customizing) { KeyboardEditor().environmentObject(settings) }
        .sheet(item: $sharingRecording) { f in ActivityView(items: [f.url]) }
        .sheet(isPresented: $showingPeople) {
            ParticipantsSheet(session: session, canShare: canShare) {
                // One sheet after the other.
                showingPeople = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { sharing = true }
            }
        }
        .sheet(isPresented: $sharing) {
            if let source = shareSource {
                ShareSessionView(core: model.core, source: source, title: session.displayTitle)
            }
        }
        .sheet(isPresented: $showingActivity) {
            if let id = activitySessionId {
                SessionActivityView(core: model.core.api(for: session.accountId), sessionId: id, title: session.displayTitle)
            }
        }
        .fullScreenCover(isPresented: $showingFiles) {
            if let f = filesSource {
                FilesScreen(core: model.core, title: session.label, source: f, ops: opsApi)
            }
        }
        .sheet(item: Binding(get: { tunnelsHost.map(SelectedHost.init) }, set: { tunnelsHost = $0?.host })) { e in
            TunnelsView(host: e.host, port: tunnelPort).environmentObject(model)
        }
        .sheet(isPresented: $opsOpen) {
            if let h = hostRecord, let api = opsApi {
                HostOpsSheet(api: api, title: h.displayName, onType: session.canWrite ? { typeOpsCommand($0) } : nil) { port in
                    // One sheet after the other.
                    opsOpen = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        tunnelPort = port
                        tunnelsHost = h
                    }
                }
            }
        }
        .sheet(item: Binding(get: { certificatesOf.map(SelectedHost.init) }, set: { certificatesOf = $0?.host })) { e in
            ConnectionCertificatesView(host: e.host).environmentObject(model)
        }
        .sheet(item: $filling) { e in
            SnippetRunForm(snippet: e.snippet, run: e.action.run,
                           hostId: e.action.everywhere ? nil : session.hostId, accountId: session.accountId,
                           everyTargetHasHost: e.action.everywhere ? sessions.open.allSatisfy { $0.hostId != nil } : session.hostId != nil) { values, vars in
                useSnippet(e.snippet, e.action, values: values, vars: vars)
            }
            .environmentObject(model)
        }
        .sheet(isPresented: $quickConnect) {
            QuickConnectView { host, strict in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { sessions.connect(host, strict: strict) }
            }
            .environmentObject(model)
            .environmentObject(account)
        }
        .sheet(isPresented: $showingSettings) {
            SettingsView(closable: true)
                .environmentObject(model)
                .environmentObject(account)
                .environmentObject(sessions)
                .environmentObject(settings)
                .environmentObject(model.tunnels)
        }
        .sheet(item: $sessions.pasteRequest) { r in
            PasteConfirmView(request: r, broadcastCount: sessions.receivesBroadcast(r.session) ? sessions.broadcastCount : 0)
                .environmentObject(settings)
        }
        .confirmationDialog("common.terminate_session.title", isPresented: $terminating, titleVisibility: .visible) {
            Button("common.terminate", role: .destructive) {
                (session as? ServerTerminal)?.terminate()
                sessions.close(session.id)
            }
        } message: {
            Text("common.terminate_session.message")
        }
        .onChange(of: settings.fontSize) { _ in sessions.applyAppearance() }
        .onChange(of: settings.terminalThemeId) { _ in sessions.applyAppearance() }
        .onChange(of: settings.fontId) { _ in sessions.applyAppearance() }
        .onChange(of: settings.keyboard) { _ in sessions.applyKeyboard() }
        .onChange(of: settings.optionAsMeta) { _ in sessions.applyAppearance() }
        .onChange(of: session.id) { _ in
            finding = false
            monitorOpen = false
        }
        // The latency every few seconds while this terminal is on screen and
        // connected (again at once when it connects).
        .task(id: "\(session.id)/\(session.state == .connected)") { await session.pollLatency() }
        .onChange(of: sessions.copilotOpen) { open in
            // On a phone it covers the terminal: hide the keyboard and the quick panel.
            guard open, !side else { return }
            sessions.quickPanelOpen = false
            _ = session.view.resignFirstResponder()
        }
        .onChange(of: sessions.quickPanelOpen) { open in
            guard open else { return }
            if side {
                // The bar's grid button shows the side panel.
                sessions.quickPanelOpen = false
                settings.sidePanel = true
            } else {
                _ = session.view.resignFirstResponder()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { n in
            copilotKeyboard = sessions.copilotOpen && !side && !session.view.isFirstResponder
            guard session.view.isFirstResponder else { return }
            if let frame = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, frame.height > 150 {
                keyboardHeight = frame.height
            }
            // Touching the terminal with the panel open goes back to the keyboard.
            sessions.quickPanelOpen = false
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            copilotKeyboard = false
        }
    }

    /// Nothing covers the terminal: its keyboard shortcuts are on (SwiftUI
    /// keeps them active under the sheets it presents).
    private var shortcutsEnabled: Bool {
        let covered: [Bool] = [
            session.prompt != nil, customizing, showingPeople, sharing, showingActivity, showingFiles,
            tunnelsHost != nil, opsOpen, filling != nil, sessions.pasteRequest != nil, terminating, quickConnect, showingSettings,
            showingShortcuts, closingAll, renaming != nil, sharingRecording != nil, desktop?.covered ?? false,
        ]
        return !covered.contains(true)
    }

    /// A snippet from the quick panel with its values: here (and in the
    /// panes while broadcasting) or in every open terminal, each one with its
    /// own host's built-ins (`{{host}}`, `{{user}}`...).
    private func useSnippet(_ sn: Snippet, _ action: SnippetAction, values: [String: String], vars: [SnipVar]) {
        let core = model.core
        func text(_ s: TerminalSession) -> String {
            SnippetEngine.render(sn.script, values: values, vars: vars,
                                 context: SnippetEngine.context(core, hostId: s.hostId, accountId: s.accountId)) ?? sn.script
        }
        if action.everywhere {
            let n = sessions.sendToAll(text, run: action.run)
            session.showFlash(String(localized: "snippets.sent_to_open \(n)"))
        } else if action.run {
            session.run(text(session))
        } else {
            session.paste(text(session))
        }
    }

    /// The terminal with its bars, and the quick panel or the copilot on the
    /// side (tablet).
    private var terminalArea: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                if embedded {
                    desktopBar
                } else {
                    topBar
                    tabs
                }
                if finding {
                    TerminalFindBar(session: session) { finding = false }
                        .id(session.id)
                }
                if sessions.broadcastActive {
                    BroadcastBanner()
                }
                if monitorOpen, let api = opsApi {
                    LiveMonitorStrip(api: api) { monitorOpen = false }.id(api.hostId)
                }
                // One terminal, or several side by side on an iPad.
                PaneArea(focused: session) { s in
                    sessions.focus(s.id)
                    showingPeople = true
                }
                if sessions.quickPanelOpen && !side {
                    GeometryReader { geo in
                        panel.frame(height: max(220, keyboardHeight - geo.safeAreaInsets.bottom))
                    }
                    .frame(height: max(220, keyboardHeight - bottomInset))
                    .transition(.move(edge: .bottom))
                }
            }
            if side && settings.sidePanel && !sessions.copilotOpen {
                Divider().overlay(theme.foregroundColor.opacity(0.15))
                panel.frame(width: 340)
                    .transition(.move(edge: .trailing))
            }
            if side && sessions.copilotOpen {
                // On a tablet the copilot goes on the side (instead of the quick panel).
                Divider().overlay(theme.foregroundColor.opacity(0.15))
                copilotPanel.frame(width: 380)
                    .transition(.move(edge: .trailing))
            }
        }
    }

    private var copilotPanel: some View {
        CopilotPanel(copilot: sessions.copilot(for: session), session: session) {
            sessions.copilotOpen = false
        }
        // A new conversation view for each tab (as before the split view).
        .id(session.id)
    }

    /// On a phone the copilot slides in from the right (85 % of the width) and
    /// closes by dragging it to the right, with the X or by tapping outside.
    @ViewBuilder private var phoneCopilot: some View {
        if sessions.copilotOpen && !side {
            GeometryReader { geo in
                copilotPanel
                    .frame(width: geo.size.width * 0.85)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            }
            .offset(x: copilotDrag)
            .simultaneousGesture(
                DragGesture(minimumDistance: 24)
                    .onChanged { v in
                        guard abs(v.translation.width) > abs(v.translation.height) else { return }
                        copilotDrag = max(0, v.translation.width)
                    }
                    .onEnded { v in
                        if copilotDrag > 90 || (copilotDrag > 0 && v.predictedEndTranslation.width > 240) {
                            sessions.copilotOpen = false
                        }
                        withAnimation(.easeOut(duration: 0.2)) { copilotDrag = 0 }
                    }
            )
            .transition(.move(edge: .trailing))
        }
    }

    private func toggleCopilot() {
        sessions.copilotOpen.toggle()
    }

    private var bottomInset: CGFloat {
        (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.windows.first?.safeAreaInsets.bottom ?? 0
    }

    private var panel: some View {
        QuickPanel(
            session: session,
            side: side,
            onKeyboard: {
                sessions.quickPanelOpen = false
                _ = session.view.becomeFirstResponder()
            },
            onCustomize: { customizing = true },
            onFill: { sn, action in filling = SnippetChoice(snippet: sn, action: action) },
            onUse: { sn, action in useSnippet(sn, action, values: [:], vars: []) }
        )
        .id(session.id)
    }

    /// Grid button: opens or closes the panel.
    private func togglePanel() {
        if side && sessions.copilotOpen {
            // They share the side: the quick panel replaces the copilot.
            sessions.copilotOpen = false
            settings.sidePanel = true
        } else if side {
            settings.sidePanel.toggle()
        } else if sessions.quickPanelOpen {
            sessions.quickPanelOpen = false
            _ = session.view.becomeFirstResponder()
        } else {
            sessions.quickPanelOpen = true
        }
    }

    private var topBar: some View {
        HStack(spacing: 4) {
            Button { sessions.showing = false } label: {
                Image(systemName: "chevron.down").font(.headline).frame(width: 40, height: 40).contentShape(Rectangle()).hoverEffect()
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(session.displayTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(subtitle).font(.caption2).foregroundColor(.secondary).lineLimit(1)
            }
            // The private network its host goes through: "via Office".
            TerminalNetworkVia(hostId: session.hostId, accountId: session.accountId).padding(.leading, 4)
            if showsLatency { latencyBadge.padding(.leading, 4) }
            if recordingPath != nil { recordingBadge }
            // Teams security: the access window's time left and "Recorded".
            TerminalAccessPills(accountId: session.accountId, hostId: session.hostId).padding(.leading, 4)
            Spacer()
            pasteButton
            if sessions.splitAvailable {
                SplitMenu(session: session, accent: SwiftUI.Color(hex: theme.accent))
            }
            if !side {
                Button { toggleKeyboard() } label: { Image(systemName: "keyboard").frame(width: 36, height: 40).contentShape(Rectangle()).hoverEffect() }
                    .accessibilityLabel("terminal.keyboard")
            }
            gestureButton
            if showsPeopleButton { peopleButton }
            if aiAllowed { copilotButton }
            panelButton
            moreMenu
        }
        .padding(.horizontal, 4)
        .background(theme.barColor)
    }

    /// The desktop app's toolbar: the host and where the session runs, then
    /// SFTP, copy and paste, the split view, sharing, the copilot, the quick
    /// panel and the rest of the actions.
    private var desktopBar: some View {
        HStack(spacing: 4) {
            Circle().fill(stateColor).frame(width: 8, height: 8).padding(.leading, 10)
            VStack(alignment: .leading, spacing: 1) {
                Text(session.displayTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(subtitle).font(.caption2).foregroundColor(.secondary).lineLimit(1)
            }
            .padding(.leading, 4)
            placeBadge
            if session.isTelnet { TelnetBadge() }
            if session.isMosh { MoshBadge() }
            TerminalNetworkVia(hostId: session.hostId, accountId: session.accountId, color: Brand.blue)
            if showsLatency { latencyBadge }
            if recordingPath != nil { recordingBadge }
            Spacer(minLength: 8)
            if filesSource != nil {
                Button { showingFiles = true } label: { barIcon("folder") }
                    .accessibilityLabel("common.files_sftp")
            }
            Button { copySelection() } label: { barIcon("doc.on.doc") }
                .accessibilityLabel("terminal.copy")
            pasteButton
            if sessions.splitAvailable {
                SplitMenu(session: session, accent: SwiftUI.Color(hex: theme.accent))
            }
            gestureButton
            if showsPeopleButton { peopleButton }
            if canShare {
                Button { sharing = true } label: { barIcon("person.badge.plus") }
                    .accessibilityLabel("share.menu.share")
            }
            copilotButton
            panelButton
            moreMenu
        }
        .padding(.horizontal, 4)
        .frame(minHeight: 44)
        .background(theme.barColor)
    }

    private func barIcon(_ symbol: String) -> some View {
        Image(systemName: symbol).frame(width: 36, height: 40).contentShape(Rectangle()).hoverEffect()
    }

    /// "Local", "Server" or "Shared", like the desktop's badge.
    private var placeBadge: some View {
        let (text, symbol): (String, String) = !session.isOwner
            ? (String(localized: "terminal.badge.shared"), "person.2")
            : session.persistent ? (String(localized: "terminal.badge.server"), "icloud")
            : (String(localized: "terminal.badge.local"), "laptopcomputer")
        return Label(text, systemImage: symbol)
            .labelStyle(.titleAndIcon)
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .foregroundColor(SwiftUI.Color(hex: theme.accent))
            .background(SwiftUI.Color(hex: theme.accent).opacity(0.16), in: Capsule())
            .fixedSize()
    }

    /// Terminals of this device measure their latency (SSH or Telnet), and
    /// server sessions the round trip to the server.
    private var showsLatency: Bool {
        session.measuresLatency && !session.asleep
    }

    /// The recording of a terminal of this device that is recorded.
    private var recordingPath: String? { (session as? LocalTerminal)?.recordingPath }

    /// A red dot while the terminal is recorded on this device.
    private var recordingBadge: some View {
        Image(systemName: "record.circle")
            .font(.caption.weight(.semibold))
            .foregroundColor(Brand.red)
            .accessibilityLabel("terminal.recording")
            .help(Text("terminal.recording"))
    }

    /// Round trip to the host, like the desktop's: gray below 150 ms, amber
    /// below 400 ms, red above; "—" while unknown.
    private var latencyBadge: some View {
        let silence = session.silentSeconds.map(MoshTexts.silence)
        let text = silence ?? Latency.text(session.latency)
        var color: SwiftUI.Color
        switch Latency.level(session.latency) {
        case .unknown, .good: color = .secondary
        case .fair: color = Brand.amber
        case .poor: color = Brand.red
        }
        if silence != nil { color = Brand.amber }
        let help = silence != nil ? Text("terminal.mosh.silent_tooltip \(session.label)")
            : session.persistent ? Text("terminal.latency.tooltip_server") : Text("terminal.latency.tooltip_host \(session.label)")
        return Text(verbatim: text)
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundColor(color)
            .lineLimit(1)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
            .fixedSize()
            .help(help)
            .accessibilityLabel(silence != nil ? help : Text("terminal.latency.accessibility \(text)"))
    }

    private var stateColor: SwiftUI.Color {
        if session.asleep { return .secondary }
        switch session.state {
        case .connected: return Brand.green
        case .connecting: return Brand.amber
        case .closed: return Brand.red
        }
    }

    /// The selected text, or the whole screen when nothing is selected.
    private func copySelection() {
        if let text = session.view.getSelection(), !text.isEmpty {
            UIPasteboard.general.string = text
            session.showFlash(String(localized: "terminal.copied_selection"))
        } else {
            UIPasteboard.general.string = session.screenText()
            session.showFlash(String(localized: "terminal.copied_screen"))
        }
    }

    /// "Ask AI about this", like the desktop's: the selected text goes to the
    /// copilot as a removable chip (redacted by the engine before sending).
    private func askAiAboutSelection() {
        guard let text = session.view.getSelection(), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            session.showFlash(String(localized: "terminal.ask_ai.select_first"))
            return
        }
        sessions.copilot(for: session).attach(selection: text)
        sessions.copilotOpen = true
    }

    private var pasteButton: some View {
        Button { session.pasteClipboard() } label: {
            Image(systemName: "doc.on.clipboard").frame(width: 36, height: 40).contentShape(Rectangle()).hoverEffect()
        }
        .accessibilityLabel("common.paste")
    }

    @ViewBuilder private var gestureButton: some View {
        if session.gestureMode == .button {
            Button { session.toggleGestures() } label: {
                Image(systemName: session.cursorByButton ? "hand.draw.fill" : "hand.draw")
                    .frame(width: 36, height: 40).contentShape(Rectangle()).hoverEffect()
                    .foregroundColor(session.cursorByButton ? SwiftUI.Color(hex: theme.accent) : .accentColor)
            }
            .accessibilityLabel("common.move_cursor")
            .accessibilityValue(session.cursorByButton ? Text("common.on") : Text("common.off"))
        }
    }

    private var peopleButton: some View {
        Button { showingPeople = true } label: {
            peopleIcon.frame(width: 40, height: 40).contentShape(Rectangle()).hoverEffect()
        }
        .accessibilityLabel("share.participants.title")
    }

    private var copilotButton: some View {
        Button { toggleCopilot() } label: {
            Image(systemName: "sparkles")
                .frame(width: 36, height: 40).contentShape(Rectangle()).hoverEffect()
                .foregroundColor(sessions.copilotOpen ? SwiftUI.Color(hex: theme.accent) : .accentColor)
        }
        .keyboardShortcut("i", modifiers: .command)
        .accessibilityLabel("copilot.title")
    }

    private var panelButton: some View {
        Button { togglePanel() } label: {
            Image(systemName: side ? "sidebar.trailing" : "square.grid.2x2")
                .frame(width: 36, height: 40).contentShape(Rectangle()).hoverEffect()
                .foregroundColor((side ? settings.sidePanel && !sessions.copilotOpen : sessions.quickPanelOpen) ? SwiftUI.Color(hex: theme.accent) : .accentColor)
        }
        .accessibilityLabel("common.quick_panel")
    }

    private var moreMenu: some View {
        Menu {
            screenActions
            if canShare {
                Button { sharing = true } label: { Label("share.menu.share", systemImage: "person.badge.plus") }
            }
            if showsPeopleButton {
                Button { showingPeople = true } label: { Label("share.participants.title", systemImage: "person.2") }
            }
            if activitySessionId != nil {
                Button { showingActivity = true } label: { Label("activity.menu", systemImage: "clock.arrow.circlepath") }
            }
            if let path = recordingPath {
                // The .cast file so far (asciicast), to share or save to Files.
                Button { sharingRecording = RecordingFileItem(url: URL(fileURLWithPath: path)) } label: {
                    Label("terminal.menu.share_recording", systemImage: "record.circle")
                }
            }
            Divider()
            if filesSource != nil {
                Button { showingFiles = true } label: { Label("common.files_sftp", systemImage: "folder") }
            }
            if let h = host, !h.isTelnet, !session.isTelnet {
                Button {
                    tunnelPort = nil
                    tunnelsHost = h
                } label: { Label("common.tunnels", systemImage: "point.3.connected.trianglepath.dotted") }
                if opsApi != nil {
                    Button { monitorOpen.toggle() } label: { Label("ops.monitor", systemImage: "waveform.path.ecg") }
                    Button { opsOpen = true } label: { Label("ops.short", systemImage: "shippingbox") }
                }
            }
            Divider()
            tabMenu
            Divider()
            Button { session.reconnect() } label: { Label("common.reconnect", systemImage: "arrow.clockwise") }
            if session is ServerTerminal && session.isOwner {
                Button(role: .destructive) { terminating = true } label: {
                    Label("terminal.menu.terminate_server", systemImage: "power")
                }
            }
            Button { sessions.close(session.id) } label: {
                Label(session.persistent ? String(localized: "terminal.menu.close_tab_persistent") : String(localized: "common.close"),
                      systemImage: "xmark")
            }
            if sessions.open.count > 1 {
                Button(role: .destructive) { closingAll = true } label: {
                    Label("connections.disconnect_all", systemImage: "xmark.circle")
                }
            }
        } label: { Image(systemName: "ellipsis.circle").frame(width: 40, height: 40).contentShape(Rectangle()).hoverEffect() }
        .accessibilityLabel("terminal.more")
        .accessibilityIdentifier("terminal-menu")
    }

    /// Copy the screen, find, clear and the text size.
    @ViewBuilder private var screenActions: some View {
        Button { UIPasteboard.general.string = session.screenText() } label: {
            Label("terminal.menu.copy_screen", systemImage: "doc.on.doc")
        }
        Button { finding = true } label: { Label("shortcut.find", systemImage: "magnifyingglass") }
        if aiAllowed {
            Button { askAiAboutSelection() } label: { Label("terminal.menu.ask_ai", systemImage: "sparkles") }
        }
        if let h = teamCertificateHost {
            Button { certificatesOf = h } label: { Label("term.connection_details", systemImage: "checkmark.shield") }
        }
        Button { session.clearTerminal() } label: { Label("terminal.menu.clear", systemImage: "eraser") }
        Button { settings.changeFontSize(1) } label: { Label("common.font_larger", systemImage: "textformat.size.larger") }
        Button { settings.changeFontSize(-1) } label: { Label("common.font_smaller", systemImage: "textformat.size.smaller") }
    }

    /// Rename, duplicate, close the others, and the shortcuts list.
    @ViewBuilder private var tabMenu: some View {
        TabExtraActions(session: session) { renaming = session }
        Button { showingShortcuts = true } label: { Label("shortcuts.title", systemImage: "command") }
    }

    /// Your session on the server (not a relay of a terminal of this
    /// device): its activity says who typed.
    private var activitySessionId: String? {
        guard session is ServerTerminal, session.isOwner, account.loggedIn == true else { return nil }
        return session.shareSessionId
    }

    private var subtitle: String {
        if session.asleep { return String(localized: "terminal.subtitle.asleep") }
        switch session.state {
        case .connecting(let m): return m
        case .connected:
            if !session.isOwner {
                return session.canWrite ? String(localized: "share.bar.you_have_control") : session.access.shareLabel
            }
            if session.isTelnet { return String(localized: "terminal.subtitle.telnet") }
            if session.isMosh { return String(localized: "terminal.subtitle.mosh") }
            return session.persistent ? String(localized: "terminal.subtitle.server") : String(localized: "terminal.subtitle.local")
        case .closed: return session.ended?.title ?? String(localized: "terminal.disconnected")
        }
    }

    private var tabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(sessions.open) { s in
                    TabChip(session: s, selected: s.id == session.id,
                            inPane: sessions.splitActive && sessions.panes.contains(s.id),
                            onTap: { sessions.show(s.id) }, onClose: { sessions.close(s.id) },
                            onRename: { renaming = s })
                }
                Button { sessions.showing = false } label: {
                    Image(systemName: "plus").frame(width: 32, height: 30).contentShape(Rectangle()).hoverEffect()
                }
                .accessibilityLabel("terminal.open_another")
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
        }
        .background(theme.barColor)
    }

    // ----- Live sharing -----

    /// The participants button: server sessions (yours or shared with you)
    /// and terminals of this device that are shared.
    private var showsPeopleButton: Bool {
        guard !session.asleep, session.ended == nil else { return false }
        return session is ServerTerminal || session.shareAttached
    }

    /// People icon with how many others are inside (and a dot for requests).
    private var peopleIcon: some View {
        let others = session.others.count
        return ZStack(alignment: .topTrailing) {
            Image(systemName: others > 0 ? "person.2.fill" : "person.2")
                .foregroundColor(others > 0 ? SwiftUI.Color(hex: theme.accent) : .accentColor)
            if !session.requests.isEmpty {
                Circle().fill(Brand.red).frame(width: 8, height: 8).offset(x: 4, y: -2)
            } else if others > 0 {
                Text(verbatim: "\(others)")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(SwiftUI.Color(hex: theme.accent), in: Capsule())
                    .offset(x: 8, y: -6)
            }
        }
    }

    /// Yours, connected and signed in: it can be shared from here.
    private var canShare: Bool {
        guard session.isOwner, session.state == .connected else { return false }
        if let server = session as? ServerTerminal {
            // Through the session's own account (signed in), whichever is current.
            let signedIn = server.accountId.map { account.account($0)?.status == .active } ?? (account.loggedIn == true)
            return signedIn && server.sessionId != nil && server.link == nil
        }
        return account.loggedIn == true && session is LocalTerminal
    }

    private var shareSource: ShareSource? {
        if let server = session as? ServerTerminal, let id = server.sessionId { return .server(sessionId: id, accountId: server.accountId) }
        if let local = session as? LocalTerminal { return .local(local) }
        return nil
    }

    /// SFTP over this terminal's connection, or from the server if the
    /// session lives there.
    private var filesSource: FileBrowser.Source? {
        // Telnet terminals have no SFTP (`connection` is nil for them).
        if let local = session as? LocalTerminal, let c = local.connection { return .session(c) }
        // A Mosh terminal that outlived its SSH connection: another one.
        if session.isMosh, let h = session.hostId { return .connect(hostId: h, accountId: session.accountId) }
        if session is ServerTerminal, session.isOwner, let h = session.hostId { return .server(hostId: h, accountId: session.accountId) }
        return nil
    }

    private var host: SshHost? {
        session.hostId.flatMap { try? model.core.getHost(id: $0, accountId: session.accountId) }
    }

    private func toggleKeyboard() {
        if sessions.quickPanelOpen {
            sessions.quickPanelOpen = false
            _ = session.view.becomeFirstResponder()
        } else if session.view.isFirstResponder {
            _ = session.view.resignFirstResponder()
        } else {
            _ = session.view.becomeFirstResponder()
        }
    }
}

private struct TabChip: View {
    @ObservedObject var session: TerminalSession
    let selected: Bool
    /// On screen in the split view.
    var inPane = false
    let onTap: () -> Void
    let onClose: () -> Void
    let onRename: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if inPane { Image(systemName: "rectangle.split.2x1").font(.caption2).foregroundColor(.secondary) }
            if session.persistent { Image(systemName: "icloud").font(.caption2).foregroundColor(.secondary) }
            if !session.others.isEmpty { Image(systemName: "person.2.fill").font(.caption2).foregroundColor(.secondary) }
            Circle().fill(session.asleep ? SwiftUI.Color.secondary : color).frame(width: 7, height: 7)
            Text(session.displayTitle).font(.footnote).lineLimit(1).frame(maxWidth: 140)
            Button(action: onClose) { Image(systemName: "xmark").font(.caption2).foregroundColor(.secondary) }
                .buttonStyle(.plain)
                .accessibilityLabel("common.close")
        }
        .padding(.horizontal, 10).frame(height: 30)
        .background(selected ? Color.white.opacity(0.1) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .hoverEffect(.highlight)
        .onTapGesture(perform: onTap)
        // Secondary click (trackpad, mouse) or a long press.
        .contextMenu {
            Button(action: onTap) { Label("shortcut.show_tab", systemImage: "terminal") }
            TabExtraActions(session: session, onRename: onRename)
            Button(role: .destructive, action: onClose) {
                Label(session.persistent ? String(localized: "terminal.menu.close_tab_persistent") : String(localized: "common.close"),
                      systemImage: "xmark")
            }
        }
    }

    private var color: SwiftUI.Color {
        switch session.state {
        case .connected: return Brand.green
        case .connecting: return Brand.amber
        case .closed: return Brand.red
        }
    }
}

/// The terminal of a session, in its viewport (which zooms it when a
/// read-only guest keeps the owner's size). A tap focuses it (split view).
struct SwiftTermView: UIViewRepresentable {
    let viewport: TerminalViewport
    var onTap: (() -> Void)?

    func makeUIView(context: Context) -> TerminalViewport {
        viewport.onTap = onTap
        return viewport
    }

    func updateUIView(_ uiView: TerminalViewport, context: Context) {
        uiView.onTap = onTap
    }
}

private struct RecordingFileItem: Identifiable {
    let url: URL
    var id: String { url.path }
}

private struct SnippetChoice: Identifiable {
    let snippet: Snippet
    let action: SnippetAction
    var id: String { snippet.id }
}

/// Dialog for the server's fingerprint or for passwords and codes.
struct AuthPromptView: View {
    let prompt: AuthPrompt
    let onClose: () -> Void

    @State private var answers: [String] = []

    var body: some View {
        NavigationView {
            Form { content }
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("common.cancel") { respond(nil) }.keyboardShortcut(.cancelAction)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if isKeyChange {
                            // Not the default action: you have to mean it.
                            Button("auth.key_changed.trust") { respond(answers) }.foregroundColor(.red)
                        } else {
                            Button(isHostKey ? String(localized: "auth.trust") : String(localized: "common.ok")) { respond(answers) }
                        }
                    }
                }
        }
        .onAppear {
            if case .fields(let req) = prompt.kind {
                answers = Array(repeating: "", count: req.fields.count)
            }
        }
    }

    private var isHostKey: Bool {
        if case .hostKey = prompt.kind { return true }
        return false
    }

    private var isKeyChange: Bool {
        if case .hostKeyChanged = prompt.kind { return true }
        return false
    }

    private var title: String {
        switch prompt.kind {
        case .hostKey: return String(localized: "auth.unknown_server")
        case .hostKeyChanged: return String(localized: "auth.key_changed.title")
        case .fields(let req):
            switch req.kind {
            case .password: return String(localized: "common.password")
            case .passphrase: return String(localized: "auth.passphrase")
            case .keyboardInteractive: return req.title.isEmpty ? String(localized: "auth.authentication") : req.title
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch prompt.kind {
        case let .hostKey(host, _, keyType, fingerprint):
            Section {
                Text("auth.host_key.message \(host)")
                HStack {
                    Text("common.type")
                    Spacer()
                    Text(keyType).foregroundColor(.secondary)
                }
                Text(fingerprint)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
            }
        case .hostKeyChanged(let change):
            HostKeyChangeSections(change: change)
        case .fields(let req):
            if !req.instructions.isEmpty {
                Section { Text(req.instructions) }
            }
            Section(req.host) {
                ForEach(Array(req.fields.enumerated()), id: \.offset) { i, field in
                    if i < answers.count {
                        if field.echo {
                            TextField(field.text, text: $answers[i])
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } else {
                            SecureField(field.text, text: $answers[i])
                                .onSubmit { respond(answers) }
                        }
                    }
                }
            }
        }
    }

    private func respond(_ value: [String]?) {
        prompt.respond(value)
        onClose()
    }
}

/// A known server presents another key: the warning, the key type and
/// both fingerprints (the saved one and the new one).
private struct HostKeyChangeSections: View {
    let change: HostKeyChange

    private var place: String { change.port == 22 ? change.host : "\(change.host):\(change.port)" }

    var body: some View {
        Section {
            Label {
                Text("auth.key_changed.message \(place)")
            } icon: {
                Image(systemName: "exclamationmark.shield.fill").foregroundColor(.red)
            }
            HStack {
                Text("common.type")
                Spacer()
                Text(change.keyType).foregroundColor(.secondary)
            }
        }
        Section("auth.key_changed.old") { fingerprint(change.oldFingerprint) }
        Section {
            fingerprint(change.newFingerprint)
        } header: {
            Text("auth.key_changed.new")
        } footer: {
            Text("auth.key_changed.footer")
        }
    }

    private func fingerprint(_ text: String) -> some View {
        Text(text)
            .font(.system(.footnote, design: .monospaced))
            .textSelection(.enabled)
    }
}

/// The terminal's light or dark look: for the whole screen it covers, or
/// only for itself in a tab of the desktop layout (the window keeps the
/// app's look).
private struct TerminalColorScheme: ViewModifier {
    let light: Bool
    let embedded: Bool

    func body(content: Content) -> some View {
        if embedded {
            content.environment(\.colorScheme, light ? .light : .dark)
        } else {
            content.preferredColorScheme(light ? .light : .dark)
        }
    }
}

/// Sheets and dialogs of the terminal's menu: the keyboard shortcuts,
/// "Disconnect all" (asking first) and renaming a tab.
private struct TerminalExtraSheets: ViewModifier {
    @Binding var showingShortcuts: Bool
    @Binding var closingAll: Bool
    @Binding var renaming: TerminalSession?
    @EnvironmentObject private var sessions: Sessions

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showingShortcuts) { ShortcutsSheet() }
            .confirmationDialog("connections.disconnect_all.title", isPresented: $closingAll, titleVisibility: .visible) {
                Button("connections.disconnect_all", role: .destructive) { sessions.closeAll() }
            } message: { Text("connections.disconnect_all.message") }
            .tabRenameAlert($renaming)
    }
}
