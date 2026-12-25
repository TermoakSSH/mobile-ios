import Foundation

// Pure rules of the AI screens (no engine types, so the unit tests compile
// this file on its own): what a new task asks for, the provider and model
// choice, why a provider can't be used, how long a host took, and the labels
// of the copilot's context chips. AiEngine.swift turns them into the
// engine's typed requests.

/// What a new task asks for, cleaned up (the permissions go apart: they are
/// the engine's `AiPermissionMode`).
struct NewAiTask: Equatable {
    var prompt: String
    /// `provider` or `provider::model` (`nil`: the server's default).
    var provider: String?
    /// `low`, `medium`, `high`, and `xhigh` or `max` since 0.8 (`nil`: the provider's default).
    var effort: String?
    var hostIds: [String] = []
    /// Every host of this group (and its subgroups).
    var groupId: String?
    /// Every host with this tag.
    var tag: String?
    /// One conversation per host, with the per-host table.
    var fanOut = false
    /// A numbered plan to approve or edit before acting.
    var planFirst = false
    /// The routine job it starts from (its id, server 0.8).
    var profile: String?

    var cleanPrompt: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
    var cleanProvider: String? { provider.flatMap { $0.isEmpty ? nil : $0 } }
    var cleanEffort: String? { effort.flatMap { $0.isEmpty ? nil : $0 } }
    var cleanTag: String? {
        guard let t = tag?.trimmingCharacters(in: .whitespaces), !t.isEmpty else { return nil }
        return t
    }

    /// `provider::model`, or the provider alone with its default model.
    static func provider(_ key: String?, model: String?) -> String? {
        guard let key, !key.isEmpty else { return nil }
        guard let model, !model.isEmpty else { return key }
        return "\(key)::\(model)"
    }
}

/// The AI chosen for a conversation. Once the conversation exists it shows
/// what it uses, and only what the person changed is sent with the next
/// message or retry: the rest stays as it is on the server.
struct AiPick: Equatable {
    /// `nil`: the server's default.
    private(set) var provider: String?
    /// `nil`: the provider's default.
    private(set) var model: String?
    private(set) var effort: String?
    private var providerChosen = false
    private var effortChosen = false

    /// What was changed (`""`: back to the default; `nil`: as it is).
    struct Change: Equatable {
        var provider: String?
        var effort: String?
    }

    /// `provider::model`, for a new conversation.
    var spec: String? { NewAiTask.provider(provider, model: model) }

    /// `nil`: nothing was changed.
    var change: Change? {
        guard providerChosen || effortChosen else { return nil }
        return Change(provider: providerChosen ? spec ?? "" : nil, effort: effortChosen ? effort ?? "" : nil)
    }

    mutating func choose(provider: String?, model: String?, effort: String?) {
        if provider != self.provider || model != self.model { providerChosen = true }
        if effort != self.effort { effortChosen = true }
        self.provider = provider
        self.model = model
        self.effort = effort
    }

    /// What the conversation uses (`spec`: its provider), unless something else is being chosen.
    mutating func follow(spec: String?, effort: String?) {
        func text(_ s: String?) -> String? { s.flatMap { $0.isEmpty ? nil : $0 } }
        if !providerChosen {
            let parts = (spec == "auto" ? "" : spec ?? "").components(separatedBy: "::")
            provider = text(parts[0])
            model = parts.count > 1 ? text(parts.dropFirst().joined(separator: "::")) : nil
        }
        if !effortChosen { self.effort = text(effort) }
    }

    /// The server has it: from now on the conversation says what it uses.
    mutating func sent() {
        providerChosen = false
        effortChosen = false
    }
}

/// The reasoning efforts (`nil`: the default), the last two since server 0.8.
func aiEfforts(all: Bool) -> [String?] { [nil, "low", "medium", "high"] + (all ? ["xhigh", "max"] : []) }

/// The routine jobs the app has its own texts for (others: the server's words).
let aiKnownProfiles: Set<String> = ["security_audit", "web_logs", "docker_diag", "disk_cleanup", "systemd_debug"]

/// The box after choosing a profile: what was typed stays, another profile's question does not.
func aiProfilePrompt(typed: String, chosen: String?, all: [String]) -> String {
    let isTheirs = all.contains(typed)
    guard let chosen else { return isTheirs ? "" : typed }
    return isTheirs || typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? chosen : typed
}

/// Why a provider can't be used, in the app's language by its stable code
/// (`AiProvider.reasonCode`); `nil` for an unknown code (the server's
/// English text is shown then).
func aiProviderReason(code: String?) -> String? {
    switch code {
    case "not_configured": return String(localized: "ai.provider.reason.not_configured")
    case "own_key_required": return String(localized: "ai.provider.reason.own_key_required")
    case "plan": return String(localized: "ai.provider.reason.plan")
    default: return nil
    }
}

/// "1 min 5 s", "800 ms": how long a host took.
func aiDuration(ms: Int64) -> String {
    if ms < 1000 { return "\(ms) ms" }
    let s = ms / 1000
    if s < 60 { return "\(s) s" }
    return s % 60 == 0 ? "\(s / 60) min" : "\(s / 60) min \(s % 60) s"
}

/// Labels of the copilot's context chips (the chips' text comes from the
/// engine, already redacted).
enum CopilotChipLabel {
    /// The command as the chip shows it: its first line, at most 32
    /// characters ("…" at the end when cut).
    static func command(_ command: String?) -> String? {
        guard let first = command?.split(separator: "\n", omittingEmptySubsequences: true).first else { return nil }
        let line = first.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return nil }
        return line.count > 32 ? String(line.prefix(31)) + "…" : line
    }

    /// Lines of a selection (a final newline doesn't count).
    static func lines(_ text: String) -> Int {
        var t = Substring(text)
        while t.last == "\n" { t = t.dropLast() }
        return t.isEmpty ? 0 : t.split(separator: "\n", omittingEmptySubsequences: false).count
    }
}
