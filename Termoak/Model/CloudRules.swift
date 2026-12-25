import Foundation

// Cloud integrations (server 0.8) without the interface nor the engine's
// types, so the unit tests compile this file on its own (with OpsRules.swift
// for the JSON): what each provider asks for, the bodies of the requests and
// the server's answers. The web (cloud-logic.js), the desktop
// (cloud_model.rs) and Android (CloudApi.kt) have the same rules.

/// An account of a provider (or a Proxmox VE cluster) whose servers are hosts of a vault.
struct CloudIntegration: Equatable, Identifiable {
    var id: String
    var vaultId: String
    var provider: String
    var name: String
    var endpoint: String?
    var defaultUser = "root"
    var tagPrefix: String?
    /// End of its token.
    var hint = ""
    var networkId: String?
    /// The certificate that was accepted (Proxmox).
    var tlsFingerprint: String?
    /// Minutes between automatic syncs (0: only by hand).
    var autoSyncMinutes = 0
    var lastSyncAt: Int64?
    var lastCount = 0
    var lastError: String?
}

struct CloudSyncReport: Equatable {
    struct Skipped: Equatable {
        let label: String
        /// `no_address` or `invalid`.
        let reason: String
    }

    var discovered = 0
    var created = 0
    var updated = 0
    /// Their host was deleted from the vault: not added again.
    var ignored = 0
    var skipped: [Skipped] = []
    /// Names of the hosts whose server the provider no longer lists.
    var missing: [String] = []

    /// Something to read besides the counts.
    var hasDetails: Bool { ignored > 0 || !skipped.isEmpty || !missing.isEmpty }
}

/// The form of an integration, as typed.
struct CloudForm: Equatable {
    var provider = "hetzner"
    /// Vault of a new one.
    var vaultId: String?
    var name = ""
    /// Empty keeps the saved one.
    var token = ""
    var endpoint = ""
    var networkId: String?
    var defaultUser = "root"
    var tagPrefix = ""
    var autoSyncMinutes = 0
}

extension CloudForm {
    init(_ it: CloudIntegration) {
        self.init(provider: it.provider, vaultId: it.vaultId, name: it.name, endpoint: it.endpoint ?? "", networkId: it.networkId,
                  defaultUser: it.defaultUser, tagPrefix: it.tagPrefix ?? "", autoSyncMinutes: it.autoSyncMinutes)
    }
}

enum CloudRules {
    static let proxmox = "proxmox"
    static let path = "/api/v1/cloud/integrations"

    struct Provider: Equatable, Identifiable {
        let id: String
        let label: String
        /// Where its tokens are created.
        let tokensUrl: String?
    }

    static let providers = [
        Provider(id: "hetzner", label: "Hetzner Cloud", tokensUrl: "https://console.hetzner.cloud/"),
        Provider(id: "digitalocean", label: "DigitalOcean", tokensUrl: "https://cloud.digitalocean.com/account/api/tokens"),
        Provider(id: "vultr", label: "Vultr", tokensUrl: "https://my.vultr.com/settings/#settingsapi"),
        Provider(id: proxmox, label: "Proxmox VE", tokensUrl: nil),
    ]

    static func label(_ id: String) -> String { providers.first { $0.id == id }?.label ?? id }

    /// Minutes between syncs that the form offers, with the current value if it was set with the API.
    static func syncOptions(_ current: Int) -> [Int] { Set([0, 60, 360, 1440, max(0, current)]).sorted() }

    /// Proxmox address as people type it: `pve.lan` is `https://pve.lan:8006`. `nil` if it is not one.
    static func proxmoxUrl(_ text: String) -> String? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let u = URLComponents(string: raw.contains("://") ? raw : "https://" + raw),
              u.scheme?.lowercased() == "https", u.user == nil, u.password == nil, var host = u.host, !host.isEmpty else { return nil }
        if host.contains(":") && !host.hasPrefix("[") { host = "[\(host)]" }
        return "https://\(host.lowercased()):\(u.port ?? 8006)"
    }

    enum Problem: Equatable { case required, endpoint }

    private static func clean(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// What is missing or wrong in the form.
    static func problem(_ form: CloudForm, creating: Bool) -> Problem? {
        if clean(form.name).isEmpty || (creating && clean(form.token).isEmpty) { return .required }
        return form.provider == proxmox && proxmoxUrl(form.endpoint) == nil ? .endpoint : nil
    }

    /// Body to create an integration, or (with `current`) to change it: only what is different.
    static func body(_ form: CloudForm, current: CloudIntegration?) -> [String: Any] {
        let user = clean(form.defaultUser).isEmpty ? "root" : clean(form.defaultUser)
        let isProxmox = form.provider == proxmox
        let endpoint = isProxmox ? proxmoxUrl(form.endpoint) ?? "" : ""
        let token = clean(form.token), name = clean(form.name), tag = clean(form.tagPrefix)
        var out: [String: Any] = [:]
        guard let current else {
            out = ["provider": form.provider, "token": token, "name": name, "default_user": user, "auto_sync_minutes": form.autoSyncMinutes]
            if let v = form.vaultId { out["vault_id"] = v }
            if !tag.isEmpty { out["tag_prefix"] = tag }
            if isProxmox {
                out["endpoint"] = endpoint
                if let n = form.networkId { out["network_id"] = n }
            }
            return out
        }
        if name != current.name { out["name"] = name }
        if user != current.defaultUser { out["default_user"] = user }
        if tag != current.tagPrefix ?? "" { out["tag_prefix"] = tag }
        if form.autoSyncMinutes != current.autoSyncMinutes { out["auto_sync_minutes"] = form.autoSyncMinutes }
        if isProxmox {
            if endpoint != current.endpoint ?? "" {
                out["endpoint"] = endpoint
                // Another server: the certificate that was accepted is not its own.
                if current.tlsFingerprint != nil { out["tls_fingerprint"] = "" }
            }
            if form.networkId != current.networkId { out["network_id"] = form.networkId ?? NSNull() }
        }
        if !token.isEmpty { out["token"] = token }
        return out
    }

    static func json(_ body: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// Whether a change is worth a sync at once.
    static func reconnects(_ body: [String: Any]) -> Bool { ["token", "endpoint", "network_id"].contains { body[$0] != nil } }

    /// `ab12...` as `AB:12:...`, to compare it with what Proxmox shows.
    static func fingerprintText(_ hex: String) -> String {
        let h = Array(hex.uppercased())
        return stride(from: 0, to: h.count, by: 2).map { String(h[$0..<min($0 + 2, h.count)]) }.joined(separator: ":")
    }

    /// The certificate a sync asks to trust, or `nil` (another error).
    static func untrustedFingerprint(code: String?, details: String?) -> String? {
        code == "cloud_tls_untrusted" ? JsonFields(details ?? "{}").text("fingerprint") : nil
    }

    static func list(_ json: String) -> [CloudIntegration] { JsonFields(json).list("integrations", integration) }

    static func integration(_ json: String) -> CloudIntegration { integration(JsonFields(json)) }

    private static func integration(_ o: JsonFields) -> CloudIntegration {
        CloudIntegration(
            id: o.string("id"), vaultId: o.string("vault_id"), provider: o.string("provider"), name: o.string("name"),
            endpoint: o.text("endpoint"), defaultUser: o.text("default_user") ?? "root", tagPrefix: o.text("tag_prefix"), hint: o.string("hint"),
            networkId: o.text("network_id"), tlsFingerprint: o.text("tls_fingerprint"), autoSyncMinutes: Int(o.int("auto_sync_minutes") ?? 0),
            lastSyncAt: o.int("last_sync_at"), lastCount: Int(o.int("last_count") ?? 0), lastError: o.text("last_error"))
    }

    static func report(_ json: String) -> CloudSyncReport {
        let o = JsonFields(json)
        return CloudSyncReport(
            discovered: Int(o.int("discovered") ?? 0), created: Int(o.int("created") ?? 0), updated: Int(o.int("updated") ?? 0),
            ignored: Int(o.int("ignored") ?? 0),
            skipped: o.list("skipped") { .init(label: $0.string("label"), reason: $0.string("reason")) },
            missing: o.list("missing") { $0.string("label") })
    }
}
