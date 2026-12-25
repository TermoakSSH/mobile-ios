import TermoakKit
import SwiftUI

// Host certificates (0.8): the authority that vouches for the hosts of a
// team (Teams → Security) or yours (Settings → SSH certificates), under the
// one for people, and "Host certificate…" of a host's menu.

/// Create the authority, its fingerprint, the `known_hosts` line for other
/// clients, rotate, disable, the hosts it signed and revocation.
struct HostCaPanel: View {
    let accountId: String
    let teamId: String?
    let teamName: String?

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var account: Accounts
    @State private var ca: HostCa?
    @State private var error: String?
    @State private var done: String?
    @State private var busy = false
    @State private var algorithm = "ed25519"
    @State private var rotating = false
    @State private var overlap = "720"
    @State private var disabling = false
    @State private var typed = ""
    @State private var revokingKey = false
    @State private var keyText = ""

    /// What to type to disable it.
    private var word: String { teamId == nil ? "personal" : (teamName ?? "").trimmingCharacters(in: .whitespaces) }

    var body: some View {
        Section {
            Text("host_ca.hint").font(.footnote).foregroundColor(.secondary)
            if let error { Text(verbatim: error).foregroundColor(Brand.red) }
            if let ca {
                if ca.exists { authority(ca) } else { none(ca) }
            } else if error == nil {
                ProgressView()
            }
            if let done { Text(verbatim: done).font(.caption).foregroundColor(Brand.green) }
        } header: { Text("host_ca.title") }

        if let ca, ca.exists, ca.canManage {
            Section {
                NavigationLink { HostCertificatesView(accountId: accountId, teamId: teamId) } label: { Label("host_ca.certs.title", systemImage: "list.bullet.rectangle") }
                    .accessibilityIdentifier("host-ca-certs")
                Button { revokingKey = true } label: { Label("host_ca.revoke_key.button", systemImage: "key.slash") }
                Button { rotating = true } label: { Label("ca.rotate.button", systemImage: "arrow.triangle.2.circlepath") }
                Button(role: .destructive) { disabling = true } label: { Label("ca.disable.button", systemImage: "xmark.shield") }
            }
            .disabled(busy)
        }
        EmptyView()
            .task(id: accountId + (teamId ?? "")) { await load() }
            .alert(Text("host_ca.rotate.title"), isPresented: $rotating) {
                TextField("ca.rotate.overlap", text: $overlap).keyboardType(.numberPad)
                Button("ca.rotate.ok") {
                    guard let h = HostCaRules.overlapHours(overlap) else { error = String(localized: "host_ca.rotate.overlap_error"); return }
                    act(String(localized: "host_ca.rotated")) { try await $0.rotate(teamId, overlapHours: h) }
                }
                Button("common.cancel", role: .cancel) {}
            } message: { Text(verbatim: String(localized: "host_ca.rotate.message") + "\n" + String(localized: "host_ca.rotate.overlap_hint")) }
            .alert(Text("host_ca.disable.title"), isPresented: $disabling) {
                TextField(word, text: $typed)
                Button("ca.disable.ok", role: .destructive) {
                    guard typed.trimmingCharacters(in: .whitespaces) == word else { error = String(localized: "ca.disable.mismatch"); return }
                    act(String(localized: "host_ca.disabled")) { try await $0.disable(teamId, confirm: word) }
                }
                Button("common.cancel", role: .cancel) {}
            } message: { Text(verbatim: String(localized: "host_ca.disable.message") + "\n" + String(localized: "ca.disable.type \(word)")) }
            .alert(Text("host_ca.revoke_key.title"), isPresented: $revokingKey) {
                TextField("host_ca.sign.key", text: $keyText)
                Button("ca.revoke_key.ok", role: .destructive) {
                    guard HostCaRules.hostKeyOk(keyText) else { error = String(localized: "ca.revoke_key.invalid"); return }
                    act(String(localized: "host_ca.revoked")) { try await $0.revokeKey(teamId, keyText) }
                }
                Button("common.cancel", role: .cancel) {}
            } message: { Text("host_ca.revoke_key.message") }
    }

    @ViewBuilder private func none(_ ca: HostCa) -> some View {
        Text("host_ca.none")
        if ca.canManage {
            Picker("ca.algorithm.label", selection: $algorithm) {
                Text("ca.algorithm.ed25519").tag("ed25519")
                Text("ca.algorithm.ecdsa").tag("ecdsa-p256")
            }
            Button("host_ca.create") { act(String(localized: "host_ca.created")) { try await $0.create(teamId, algorithm: algorithm) } }
                .disabled(busy)
                .accessibilityIdentifier("host-ca-create")
        }
    }

    @ViewBuilder private func authority(_ ca: HostCa) -> some View {
        HStack {
            Text("ca.status.active").font(.caption.weight(.semibold)).foregroundColor(Brand.green)
            Text(verbatim: [ca.algorithm ?? "", String(localized: "ca.created_at \(AccessTexts.date(ca.createdAt))"),
                            String(localized: "host_ca.signed \(ca.certificates)")].joined(separator: " · "))
                .font(.caption).foregroundColor(.secondary)
        }
        CopyRow(label: "ca.fingerprint", value: ca.fingerprint) { done = String(localized: "ca.copied.fingerprint") }
        ForEach(ca.previous, id: \.fingerprint) { p in
            Text(verbatim: String(localized: "host_ca.retiring \(p.fingerprint) \(p.until.map(AccessTexts.dateTime) ?? "")"))
                .font(.caption).foregroundColor(Brand.amber)
        }
        Text("host_ca.how")
        CopyRow(label: "host_ca.known_hosts", value: ca.knownHosts.joined(separator: "\n")) { done = String(localized: "host_ca.copied.known_hosts") }
        Text("host_ca.known_hosts_hint").font(.caption).foregroundColor(.secondary)
    }

    private func load() async {
        do {
            ca = try await HostCaApi(api: model.core.api(for: accountId)).authority(teamId)
            error = nil
        } catch {
            self.error = AccessTexts.of(error) ?? userMessage(error)
        }
    }

    private func act(_ text: String, _ call: @escaping (HostCaApi) async throws -> Void) {
        let api = HostCaApi(api: model.core.api(for: accountId))
        busy = true
        error = nil
        done = nil
        Task {
            defer { busy = false }
            do {
                try await call(api)
                await load()
                // The vaults say whose certificates to trust.
                account.sync(accountId)
                done = text
            } catch {
                self.error = AccessTexts.of(error) ?? userMessage(error)
            }
        }
    }
}

/// A value in monospaced type with a copy button.
private struct CopyRow: View {
    let label: LocalizedStringKey
    let value: String
    var onCopied: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label).font(.caption).foregroundColor(.secondary)
                Spacer()
                Button { UIPasteboard.general.string = value; onCopied() } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("common.copy")
            }
            Text(verbatim: value).font(.caption.monospaced()).textSelection(.enabled).lineLimit(6)
        }
    }
}

/// A certificate: its state, names and the host's key.
struct HostCertSummary: View {
    let cert: HostCert

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            switch cert.state(nowMs()) {
            case .valid: state(String(localized: "ca.cert.until \(AccessTexts.dateTime(cert.validBefore))"), Brand.green)
            case .soon: state(String(localized: "host_ca.cert.soon \(AccessTexts.dateTime(cert.validBefore))"), Brand.amber)
            case .expired: state(String(localized: "ca.cert.expired"), Brand.red)
            case .revoked: state(String(localized: "ca.cert.revoked"), Brand.red)
            }
            Text(verbatim: cert.principals.joined(separator: ", ")).font(.footnote)
            Text(verbatim: cert.keyFingerprint).font(.caption2.monospaced()).foregroundColor(.secondary)
        }
    }

    private func state(_ text: String, _ color: Color) -> some View {
        Text(verbatim: text).font(.caption.weight(.semibold)).foregroundColor(color)
    }
}

/// The hosts the authority signed, and revoking one.
struct HostCertificatesView: View {
    let accountId: String
    let teamId: String?
    @EnvironmentObject private var model: AppModel
    @State private var list: [HostCert]?
    @State private var error: String?
    @State private var revoking: HostCert?

    var body: some View {
        List {
            if let error { Text(verbatim: error).foregroundColor(Brand.red) }
            if let list {
                if list.isEmpty { Text("host_ca.certs.empty").foregroundColor(.secondary) }
                ForEach(list) { c in
                    let state = c.state(nowMs())
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: "#\(c.serial) · \(name(c))").font(.headline)
                        HostCertSummary(cert: c)
                        if state == .valid || state == .soon {
                            Button("ca.revoke.serial", role: .destructive) { revoking = c }.buttonStyle(.borderless).font(.footnote)
                        }
                    }
                }
            } else if error == nil {
                ProgressView()
            }
        }
        .navigationTitle("host_ca.certs.title")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .alert(Text(verbatim: String(localized: "host_ca.revoke.title \(revoking.map(name) ?? "")")),
               isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }), presenting: revoking) { c in
            Button("ca.revoke_key.ok", role: .destructive) { revoke(c) }
            Button("common.cancel", role: .cancel) {}
        } message: { c in Text(verbatim: String(localized: "host_ca.revoke.message \(name(c))")) }
    }

    private func name(_ c: HostCert) -> String {
        c.hostId.flatMap { try? model.core.getHost(id: $0, accountId: accountId) }?.displayName ?? c.principals.first ?? ""
    }

    private func load() async {
        do {
            list = try await HostCaApi(api: model.core.api(for: accountId)).certificates(teamId)
            error = nil
        } catch {
            self.error = AccessTexts.of(error) ?? userMessage(error)
        }
    }

    private func revoke(_ c: HostCert) {
        Task {
            do {
                try await HostCaApi(api: model.core.api(for: accountId)).revoke(teamId, serial: c.serial)
                await load()
            } catch {
                self.error = AccessTexts.of(error) ?? userMessage(error)
            }
        }
    }
}

/// "Host certificate…" of a host's menu: the one it has, and signing its key.
struct HostCertificateView: View {
    let host: SshHost
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var info: HostCertInfo?
    @State private var signed: SignedHost?
    @State private var error: String?
    @State private var busy = false
    @State private var how = SignHow.install
    @State private var names = ""
    @State private var days = 365
    @State private var key = ""
    @State private var copied = false

    private var api: HostCaApi { HostCaApi(api: model.core.api(for: host.accountId)) }

    var body: some View {
        NavigationView {
            Form {
                if let error { Section { Text(verbatim: error).foregroundColor(Brand.red) } }
                if let signed {
                    result(signed)
                } else if let info {
                    current(info)
                    if info.canSign { form() }
                } else if error == nil {
                    ProgressView()
                }
            }
            .navigationTitle(Text(verbatim: String(localized: "host_ca.sign.title \(host.displayName)")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(signed == nil ? LocalizedStringKey("common.cancel") : LocalizedStringKey("common.done")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if signed == nil, info?.canSign == true {
                        if busy {
                            ProgressView()
                        } else {
                            Button(info?.certificate == nil ? LocalizedStringKey("host_ca.sign.ok") : LocalizedStringKey("host_ca.sign.renew")) { sign() }
                                .disabled(how == .key && !HostCaRules.hostKeyOk(key))
                                .accessibilityIdentifier("host-sign")
                        }
                    }
                }
            }
            .task { await load() }
        }
        .navigationViewStyle(.stack)
    }

    @ViewBuilder private func current(_ info: HostCertInfo) -> some View {
        Section {
            if info.canSign { Text("host_ca.sign.hint").font(.footnote).foregroundColor(.secondary) }
            if let c = info.certificate { HostCertSummary(cert: c) } else { Text("host_ca.cert.none").foregroundColor(.secondary) }
            if !info.canSign {
                Text(info.available ? LocalizedStringKey("host_ca.sign.managers_only") : LocalizedStringKey("host_ca.sign.no_ca"))
            }
        }
    }

    @ViewBuilder private func form() -> some View {
        Section {
            TextField("web-1, web-1.example.com", text: $names)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .accessibilityLabel("host_ca.sign.names")
        } header: { Text("host_ca.sign.names") } footer: { Text(verbatim: String(localized: "host_ca.sign.names_hint \(host.address)")) }
        Section {
            Picker("host_ca.sign.days", selection: $days) {
                ForEach(HostCaRules.days, id: \.self) { d in Text(verbatim: daysText(d)).tag(d) }
            }
            Picker("host_ca.sign.how", selection: $how) {
                Text("host_ca.sign.how_install").tag(SignHow.install)
                Text("host_ca.sign.how_script").tag(SignHow.script)
                Text("host_ca.sign.how_key").tag(SignHow.key)
            }
        } footer: {
            switch how {
            case .install: Text("host_ca.sign.how_install_hint")
            case .script: Text("host_ca.sign.how_script_hint")
            case .key: Text("host_ca.sign.how_key_hint")
            }
        }
        if how == .key {
            Section {
                TextField("ssh-ed25519 AAAA…", text: $key, axis: .vertical)
                    .font(.footnote.monospaced()).lineLimit(2...5)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            } header: { Text("host_ca.sign.key") } footer: {
                if !key.isEmpty && !HostCaRules.hostKeyOk(key) {
                    Text("ca.revoke_key.invalid").foregroundColor(Brand.red)
                } else {
                    Text("host_ca.sign.key_hint")
                }
            }
        }
    }

    /// Installed, or the command to run on the host.
    @ViewBuilder private func result(_ s: SignedHost) -> some View {
        Section {
            Text(s.installed ? LocalizedStringKey("host_ca.sign.installed") : LocalizedStringKey("host_ca.sign.done"))
            if let e = s.installError { Text(verbatim: String(localized: "host_ca.sign.install_failed \(e)")).foregroundColor(Brand.amber) }
            HostCertSummary(cert: s.certificate)
        }
        if !s.installed {
            let command = AccessRules.installCommand(s.script)
            Section {
                Text(verbatim: command).font(.caption2.monospaced()).lineLimit(5).textSelection(.enabled)
                Button { UIPasteboard.general.string = command; copied = true } label: { Label("ca.install.copy", systemImage: "doc.on.doc") }
                ShareLink(item: command) { Label("ca.install.share", systemImage: "square.and.arrow.up") }
                if copied { Text("ca.copied.install").font(.caption).foregroundColor(Brand.green) }
            } footer: { Text("host_ca.sign.script_hint") }
        }
    }

    private func daysText(_ d: Int) -> String {
        d % 365 == 0 ? String(localized: "host_ca.sign.years \(d / 365)") : AccessTexts.duration(d * 1440)
    }

    private func load() async {
        guard info == nil else { return }
        do {
            let i = try await api.ofHost(host.id)
            names = HostCaRules.extraNames(host.address, (i.certificate?.principals ?? []).joined(separator: ",")).joined(separator: ", ")
            info = i
        } catch {
            self.error = AccessTexts.of(error) ?? userMessage(error)
        }
    }

    private func sign() {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                signed = try await api.sign(host.id, HostCaRules.signBody(how, address: host.address, names: names, days: days, key: key))
            } catch {
                self.error = AccessTexts.of(error) ?? userMessage(error)
            }
        }
    }
}
