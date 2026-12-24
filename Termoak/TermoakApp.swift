import TermoakKit
import Combine
import SwiftUI
import UserNotifications

@main
struct TermoakApp: App {
    @StateObject private var vault = LocalVault()
    @StateObject private var settings = AppSettings()
    @ObservedObject private var lock = AppLock.shared
    /// Only to receive the home-screen Quick Actions (through its scene delegate).
    @UIApplicationDelegateAdaptor(TermoakAppDelegate.self) private var appDelegate
    @ObservedObject private var system = SystemRouter.shared
    @Environment(\.scenePhase) private var phase
    /// Link that opened the app (also before the vault is open).
    @State private var pendingURL: URL?

    /// The last link received and when (a Universal Link can arrive both
    /// ways: it is opened once).
    @State private var lastURL: (url: URL, at: Date)?

    init() {
        // Demo mode (screenshots): its settings before anything reads them.
        DemoMode.prepare()
        TerminalFont.registerBundled()
    }

    private func receive(_ url: URL) {
        if let last = lastURL, last.url == url, Date().timeIntervalSince(last.at) < 2 { return }
        lastURL = (url, Date())
        pendingURL = url
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let core = vault.core {
                    Root(core: core, settings: settings, pendingURL: $pendingURL)
                } else if let error = vault.error {
                    VStack(spacing: 12) {
                        Image(systemName: "lock.trianglebadge.exclamationmark").font(.largeTitle)
                        Text("vault.open_failed").font(.headline)
                        Text(error).font(.footnote).foregroundColor(.secondary).multilineTextAlignment(.center)
                    }
                    .padding()
                } else {
                    ProgressView()
                }
            }
            .tint(Brand.blue)
            // The app lock covers everything (also the sign-in screens).
            .overlay { AppLockOverlay(lock: lock) }
            .animation(.easeOut(duration: 0.15), value: lock.locked || lock.covered)
            .onAppear { lock.unlock() }
            .onChange(of: phase) { lock.scenePhaseChanged($0) }
            .preferredColorScheme(settings.appTheme.colorScheme)
            .task { vault.open() }
            .onOpenURL { url in receive(url) }
            // The same links, if they reach the scene delegate instead.
            .onReceive(system.$url) { url in
                guard let url else { return }
                system.url = nil
                receive(url)
            }
            // Universal Links (https://termoak.com/join/<token>): the web
            // page's activity, in case it doesn't come through onOpenURL.
            .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                if let url = activity.webpageURL { receive(url) }
            }
        }
    }
}

/// State shared by every screen.
@MainActor
final class AppModel: ObservableObject {
    let core: TermoakCore
    let settings: AppSettings
    let account: Accounts
    let sessions: Sessions
    let tunnels: Tunnels
    /// "Join with link" sheet (opened from a link or from Connections).
    @Published var joining: JoinSheetItem?
    /// A `termoak://invite` link: sign up with it.
    @Published var inviting: InviteLink?
    /// Quick connect from a home-screen Quick Action.
    @Published var quickConnecting = false
    /// The AI section over everything (a tapped push about an approval).
    @Published var showingAi = false
    /// The teams over everything (a tapped push: added to a team).
    @Published var showingTeams = false
    /// Teams security: the Access screen over everything (a tapped push about a request).
    @Published var showingAccess: AccessFocus?
    /// E2EE (0.7 phase 5c): Settings → Security over everything (a tapped notification of a pairing request).
    @Published var showingSecurity: SecurityFocus?
    private var subscriptions: Set<AnyCancellable> = []

    init(core: TermoakCore, settings: AppSettings) {
        self.core = core
        self.settings = settings
        account = Accounts(core: core)
        tunnels = Tunnels(core: core)
        sessions = Sessions(core: core, settings: settings, tunnels: tunnels)
        // A host's system detected after connecting: its logo in the lists.
        let accounts = account
        sessions.onHostChanged = { [weak accounts] in accounts?.vaultChanged.send() }
        // Teams security (0.7 phase 4d): terminals waiting for an access window connect when it opens.
        sessions.accounts = account
        AccessBook.shared.core = core
        // E2EE vaults, SSO and the audit (0.7 phase 5c): notices after a sync, pairing requests in the background.
        E2eeBook.shared.core = core
        E2eeBook.shared.$notice
            .compactMap { $0 }
            .sink { [weak accounts] text in
                E2eeBook.shared.notice = nil
                accounts?.post(String(localized: "e2ee.title"), text)
            }
            .store(in: &subscriptions)
        E2eeBook.shared.$asking
            .compactMap { $0 }
            .sink { a in BackgroundNotices.shared.notifyPairing(accountId: a.accountId, pairingId: a.request.id, device: a.request.deviceName) }
            .store(in: &subscriptions)
        BackgroundNotices.shared.onPairing = { [weak self] account, pairing in self?.showingSecurity = SecurityFocus(accountId: account, pairingId: pairing) }
        account.accessEvents
            .sink { [weak sessions] event in Task { @MainActor in await sessions?.checkWaiting(event.0) } }
            .store(in: &subscriptions)
        // What an access_request event means for you (a request to decide, yours decided…).
        account.accessEvents
            .sink { [weak accounts] event in
                guard let accounts else { return }
                let me = accounts.account(event.0)?.userId
                guard let n = AccessRules.notice(me: me, event: event.1, request: event.2) else { return }
                accounts.post(n == .created ? String(localized: "access.notice.title_request") : String(localized: "access.notice.title_decision"),
                              AccessTexts.notice(n, event.2))
            }
            .store(in: &subscriptions)
        Timer.publish(every: 20, on: .main, in: .common).autoconnect()
            .sink { [weak sessions] _ in
                guard let sessions, sessions.open.contains(where: { $0.accessNeed != nil }) else { return }
                Task { @MainActor in await sessions.checkWaiting() }
            }
            .store(in: &subscriptions)
        try? core.setDeviceName(name: DeviceName.current)
        // Aliases and "Hide email addresses" for every view that names an account.
        AccountNamesStore.shared.names = settings.accountNames
        settings.$hideEmails
            .sink { AccountNamesStore.shared.names.hideEmails = $0 }
            .store(in: &subscriptions)
        settings.$accountAliases
            .sink { AccountNamesStore.shared.names.aliases = $0 }
            .store(in: &subscriptions)
        // Sharing notices in the background become notifications; a tap
        // opens the session.
        BackgroundNotices.shared.start()
        BackgroundNotices.shared.onOpen = { [weak self] id, title, owner in
            self?.openFromNotice(sessionId: id, title: title, owner: owner)
        }
        // Push (only when the build has it): the token on every signed-in
        // account; a tap opens the AI or that session.
        Push.shared.start(core: core) { [weak accounts] in accounts?.active.map(\.id) ?? [] }
        BackgroundNotices.shared.onPush = { [weak self] target in self?.openFromPush(target) }
        // The running server sessions of every signed-in account appear as
        // sleeping tabs: at launch and when an account signs in. Those of an
        // account that signs out go away.
        account.accountsChanged
            .sink { [weak self] in
                Task { @MainActor in await self?.restoreServerSessions() }
            }
            .store(in: &subscriptions)
    }

    /// Server sessions of the signed-in accounts (only new ones are added).
    func restoreServerSessions() async {
        let active = account.list.filter { $0.status == .active }.map(\.id)
        sessions.forgetServer(keeping: Set(active))
        await sessions.restoreFromServer(accounts: active)
    }

    /// A link was opened (`termoak://join?…`, `https://…/join/<token>`,
    /// `termoak://invite?…` or `https://…/invite/<code>`), read by the
    /// engine's `parseLink`. Returns whether it was one of ours.
    @discardableResult
    func handleURL(_ url: URL) -> Bool {
        switch AppLink(url) {
        case .invite(let invite)?:
            openInvite(invite)
            return true
        case .join(let link)?:
            if sessions.showing {
                // The terminal covers the home screen: close it first so the
                // sheet can be shown.
                sessions.showing = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    self?.joining = JoinSheetItem(link: link)
                }
            } else {
                joining = JoinSheetItem(link: link)
            }
            return true
        case .quickConnect?, nil:
            return false
        }
    }

    /// The sign-up form of an invitation's server with its code.
    func openInvite(_ invite: InviteLink) {
        // The terminal (or the join sheet) covers the home screen: close it first.
        let covered = sessions.showing || joining != nil
        sessions.showing = false
        joining = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + (covered ? 0.6 : 0)) { [weak self] in
            self?.inviting = invite
        }
    }

    /// Joins after the sheet closes (the terminal opens over the home screen).
    func join(_ link: JoinLink, mode: ServerTerminal.JoinMode, title: String) {
        joining = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.sessions.join(link, mode: mode, title: title)
        }
    }

    /// A notice of the events WebSocket about sessions.
    func sessionNotice(_ n: ShareNotice) {
        guard let id = n.sessionId else { return }
        let onScreen = sessions.showing && sessions.current?.shareSessionId == id
        switch n.type {
        case "session_shared":
            sessions.notices.post(ShareToast(kind: .shared, sessionId: id, title: n.title, name: n.by ?? "", participantId: nil))
            BackgroundNotices.shared.notify(.shared, sessionId: id, title: n.title, name: n.by ?? "", participantId: nil)
        case "join_request", "control_request":
            guard let pid = n.participantId else { return }
            let join = n.type == "join_request"
            BackgroundNotices.shared.notify(join ? .join : .control, sessionId: id, title: n.title,
                                            name: n.participantName ?? "", participantId: pid)
            // The terminal on screen already shows it.
            if onScreen { return }
            sessions.notices.post(ShareToast(kind: join ? .join : .control, sessionId: id,
                                             title: n.title, name: n.participantName ?? "", participantId: pid))
        case "control_granted", "control_revoked":
            // You were given the keyboard of a session you joined, or it was
            // taken back (the terminal on screen says it itself).
            if onScreen { return }
            sessions.notices.post(ShareToast(kind: n.type == "control_granted" ? .controlGranted : .controlRevoked,
                                             sessionId: id, title: n.title, name: n.by ?? "", participantId: nil))
        default:
            break
        }
    }

    /// A home-screen Quick Action: Quick connect, Join with a link (over the
    /// home screen: a terminal on screen closes first) or connect to a host.
    func perform(_ action: QuickAction) {
        switch action {
        case .quickConnect:
            overHome { $0.quickConnecting = true }
        case .join:
            overHome { $0.joining = JoinSheetItem(link: nil) }
        case .host(let id, let accountId):
            guard let host = try? core.getHost(id: id, accountId: accountId) else { return }
            sessions.connect(host, strict: host.isUseOnly && account.isStrict(accountId: host.accountId, vaultId: host.vaultId))
        }
    }

    private func overHome(_ show: @escaping (AppModel) -> Void) {
        let covered = sessions.showing
        sessions.showing = false
        DispatchQueue.main.asyncAfter(deadline: .now() + (covered ? 0.6 : 0.1)) { [weak self] in
            if let self { show(self) }
        }
    }

    /// A push notification was tapped (or Approve / Deny / Open): the AI
    /// (its approvals), that session, the teams, or just the app (a security
    /// key request: the vault opens behind the app lock and the events socket
    /// answers it). Nothing is decided here.
    private func openFromPush(_ route: PushRoute) {
        switch route {
        case .none, .app, .securityKey:
            break
        case .remove(let tag):
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [tag])
        case .ai:
            joining = nil
            sessions.showing = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.showingAi = true }
        case .session(let id, let title, let owner):
            openFromNotice(sessionId: id, title: title, owner: owner)
        case .teams:
            joining = nil
            sessions.showing = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.showingTeams = true }
        case .access(let requestId, let mine, let decide):
            // The Access screen on that request; Approve/Deny only open its confirmation there.
            joining = nil
            sessions.showing = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.showingAccess = AccessFocus(requestId: requestId, mine: mine, decide: decide)
            }
        }
    }

    /// A notification was tapped: to that session (over whatever is on screen).
    private func openFromNotice(sessionId: String, title: String, owner: Bool) {
        joining = nil
        sessions.openSession(sessionId, title: title, owner: owner)
    }
}

private struct Root: View {
    @StateObject private var model: AppModel
    @Environment(\.scenePhase) private var phase
    @Binding var pendingURL: URL?
    @ObservedObject private var system = SystemRouter.shared

    init(core: TermoakCore, settings: AppSettings, pendingURL: Binding<URL?>) {
        _model = StateObject(wrappedValue: AppModel(core: core, settings: settings))
        _pendingURL = pendingURL
    }

    /// Opens the link that arrived (an invitation link to join a session).
    private func openPendingURL() {
        guard let url = pendingURL else { return }
        pendingURL = nil
        model.handleURL(url)
    }

    var body: some View {
        RootContent()
            .onAppear { openPendingURL() }
            .onChange(of: pendingURL) { _ in openPendingURL() }
            // A home-screen Quick Action (also the one that launched the app).
            .onReceive(system.$action) { action in
                guard let action else { return }
                system.action = nil
                model.perform(action)
            }
            .environmentObject(model)
            .environmentObject(model.account)
            .environmentObject(model.sessions)
            .environmentObject(model.settings)
            .environmentObject(model.tunnels)
            .task {
                await model.account.refresh()
                await model.restoreServerSessions()
                model.account.sync()
                RecentHostsStore.updateShortcutItems(core: model.core)
                await DemoDirector.start(model)
            }
            .onChange(of: phase) { newPhase in
                BackgroundNotices.shared.inBackground = newPhase == .background
                #if SECURITY_KEYS
                // A server's security key request is only taken in front (NFC
                // and the sheet need it; the NFC sheet itself makes the app inactive).
                AppSecurityKeys.shared.setActive(newPhase != .background)
                #endif
                switch newPhase {
                case .background:
                    model.sessions.enterBackground()
                    // The icon's Quick Actions with the hosts of now.
                    RecentHostsStore.updateShortcutItems(core: model.core)
                case .active:
                    model.sessions.returnedToForeground()
                    Task {
                        await model.account.refresh()
                        await model.sessions.refreshServer(accounts: model.account.list.filter { $0.status == .active }.map(\.id))
                    }
                default: break
                }
            }
    }
}

private struct RootContent: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var account: Accounts
    @ObservedObject private var e2ee = E2eeBook.shared
    @Environment(\.scenePhase) private var scenePhase

    /// A pairing request to show now (in front only; in the background it is a notification).
    private var pairingAsk: PairingAsk? {
        guard scenePhase == .active, let a = e2ee.asking, model.showingSecurity == nil else { return nil }
        return PairingAsk(accountId: a.accountId, request: a.request)
    }
    @EnvironmentObject private var sessions: Sessions
    @EnvironmentObject private var settings: AppSettings
    /// Regular on an iPad with room (or an iPhone Plus/Pro Max in
    /// landscape): the desktop layout, as Settings says.
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var welcomeDone = false
    /// The welcome screen is on: it stays until it finishes (an account
    /// waiting for its email code is already in the list).
    @State private var inWelcome = false

    var body: some View {
        Group {
            if account.loggedIn == nil {
                ProgressView()
            } else if (account.list.isEmpty || inWelcome) && !settings.noServer && !welcomeDone
                        && model.joining == nil && sessions.open.isEmpty {
                LoginView(welcome: true) { welcomeDone = true }
                    .onAppear { inWelcome = true }
            } else if usesDesktopLayout(sizeClass, settings.wideLayout) {
                // iPad with room: like the desktop app (tabs on top, sidebar).
                DesktopShell()
            } else {
                Home()
                    .overlay(alignment: .top) { ShareToasts(notices: sessions.notices) }
                    // The terminal closes itself (`sessions.showing = false`).
                    // The cover also goes away when rotating or a new layout
                    // setting turns this into the desktop layout: the
                    // terminal stays on screen there (its connection lives in
                    // `sessions` either way).
                    .fullScreenCover(isPresented: Binding(get: { sessions.showing }, set: { _ in })) {
                        TerminalScreenView()
                            .environmentObject(model)
                            .environmentObject(model.account)
                            .environmentObject(sessions)
                            .environmentObject(settings)
                            .environmentObject(model.tunnels)
                    }
            }
        }
        // Quick connect from a home-screen Quick Action.
        .sheet(isPresented: $model.quickConnecting) {
            QuickConnectView { host, strict in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { sessions.connect(host, strict: strict) }
            }
            .environmentObject(model)
            .environmentObject(account)
        }
        // A tapped push about a team you were added to.
        .sheet(isPresented: $model.showingTeams) {
            NavigationView {
                TeamsView().toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("common.done") { model.showingTeams = false } }
                }
            }
            .navigationViewStyle(.stack)
            .environmentObject(model)
            .environmentObject(account)
        }
        // A tapped push about an access request: the Access screen.
        .sheet(item: $model.showingAccess) { focus in
            NavigationView {
                AccessView(focus: focus).toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("common.done") { model.showingAccess = nil } }
                }
            }
            .navigationViewStyle(.stack)
            .environmentObject(model)
            .environmentObject(account)
        }
        // A tapped notification of a pairing request: Settings → Security on it.
        .sheet(item: $model.showingSecurity) { focus in
            NavigationView {
                SecurityView(accountId: focus.accountId, pairingId: focus.pairingId).toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("common.done") { model.showingSecurity = nil } }
                }
            }
            .navigationViewStyle(.stack)
            .environmentObject(model)
            .environmentObject(account)
        }
        // Another device asks for your E2EE key while the app is in front: the same six-digit code, Approve or Deny.
        .sheet(item: Binding(get: { pairingAsk }, set: { if $0 == nil { E2eeBook.shared.asking = nil } })) { a in
            PairingSheet(accountId: a.accountId, request: a.request) { E2eeBook.shared.asking = nil }
                .environmentObject(model)
        }
        // A tapped push about the AI: its tasks and approvals.
        .sheet(isPresented: $model.showingAi) {
            NavigationView {
                AiView().toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("common.done") { model.showingAi = false } }
                }
            }
            .navigationViewStyle(.stack)
                .environmentObject(model)
                .environmentObject(account)
                .environmentObject(sessions)
                .environmentObject(settings)
                .environmentObject(model.tunnels)
        }
        .sheet(item: $model.joining) { item in
            JoinLinkView(link: item.link)
                .environmentObject(model)
                .environmentObject(model.account)
        }
        // termoak://invite: the sign-up form of that server with the code.
        .sheet(item: $model.inviting) { link in
            LoginView(welcome: false, inviteLink: link) {}
                .environmentObject(account)
                .environmentObject(settings)
        }
        .onReceive(account.sessionNotices) { model.sessionNotice($0) }
        // Notices of the syncs (vaults shared or lost, changes discarded)
        // and of the update that moved the data to one store per account.
        .alert(account.notice?.title ?? "", isPresented: Binding(get: { account.notice != nil },
                                                               set: { if !$0 { account.noticeDismissed() } })) {
            Button("common.ok", role: .cancel) {}
        } message: { Text(account.notice?.message ?? "") }
        // The server asks for the email code of the current account.
        .sheet(item: $account.verifyPrompt) { p in
            LoginView(welcome: false, resume: p.account) {}
                .environmentObject(account)
                .environmentObject(settings)
        }
        .sheet(item: $account.uploadOffer) { offer in
            UploadDeviceItemsView(accountId: offer.accountId)
                .environmentObject(model)
                .environmentObject(account)
        }
    }
}

/// Settings → Security opened on a pairing request.
struct SecurityFocus: Identifiable, Equatable {
    let accountId: String
    let pairingId: String?
    var id: String { accountId + (pairingId ?? "") }
}

/// A pairing request shown over everything.
struct PairingAsk: Identifiable {
    let accountId: String
    let request: E2eePairingRequest
    var id: String { request.id }
}
