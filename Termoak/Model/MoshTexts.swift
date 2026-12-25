import Foundation
import TermoakKit

/// Texts of Mosh terminals (0.8).
enum MoshTexts {
    /// Why the terminal of `host`, set to use Mosh, was opened over SSH.
    static func unavailable(host: String, _ why: MoshProblem) -> String {
        switch why.code {
        case "not_installed": return String(localized: "terminal.mosh.not_installed \(host)")
        case "route": return String(localized: "terminal.mosh.route \(host)")
        case "no_udp": return String(localized: "terminal.mosh.no_udp \(host) \(why.port.map(String.init) ?? "?")")
        default: return String(localized: "terminal.mosh.failed \(host) \(why.detail ?? "")")
        }
    }

    /// "No answer for 12 s"; in minutes from two on.
    static func silence(_ seconds: Int) -> String {
        seconds < 120 ? String(localized: "terminal.mosh.silent \(seconds)")
            : String(localized: "terminal.mosh.silent_minutes \(seconds / 60)")
    }
}
