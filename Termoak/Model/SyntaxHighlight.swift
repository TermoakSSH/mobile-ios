import Foundation

/// The parts of a code or settings file (JSON, YAML/TOML/INI, shell, Nginx
/// and the usual languages) for the text viewer; the colours are in the view.
/// Without the interface, so the unit tests compile this file on its own.
enum SyntaxHighlight {
    /// Longer texts are shown plain.
    static let maxBytes = 80_000
    /// A line longer than this (minified JSON) stays plain.
    private static let maxLine = 5_000

    enum Kind: Equatable { case plain, comment, string, keyword, number, key }
    enum Lang: CaseIterable { case json, settings, shell, code, plain }

    struct Token: Equatable {
        let text: String
        let kind: Kind
    }

    private static let keywords: Set<String> = [
        "if", "else", "elif", "fi", "then", "for", "while", "do", "done", "case", "esac", "in", "function", "return", "export", "local",
        "true", "false", "null", "none", "nil", "fn", "let", "mut", "pub", "struct", "enum", "impl", "trait", "use", "mod", "match",
        "async", "await", "def", "class", "import", "from", "try", "except", "finally", "with", "as", "yield", "lambda", "const", "var",
        "val", "fun", "func", "package", "private", "public", "switch", "break", "continue", "guard", "select", "where", "insert",
        "update", "delete", "create", "table", "drop", "server", "location", "upstream", "listen", "proxy_pass", "root", "include",
        "worker_processes", "run", "cmd", "copy", "add", "env", "expose", "entrypoint", "workdir", "arg", "volume",
    ]

    static func language(_ filename: String) -> Lang {
        let lower = filename.lowercased()
        if lower == "dockerfile" || lower.hasSuffix(".dockerfile") { return .shell }
        guard let dot = lower.lastIndex(of: ".") else { return .plain }
        switch lower[lower.index(after: dot)...] {
        case "json", "jsonc": return .json
        case "yml", "yaml", "toml", "ini", "env", "properties", "service", "socket", "timer": return .settings
        case "sh", "bash", "zsh", "conf", "cfg", "nginx", "caddy": return .shell
        case "rs", "py", "js", "mjs", "ts", "tsx", "go", "c", "h", "cpp", "kt", "kts", "java", "swift", "sql", "rb", "php": return .code
        default: return .plain
        }
    }

    /// Whether it is worth colouring.
    static func colours(_ text: String, filename: String) -> Bool { text.utf8.count <= maxBytes && language(filename) != .plain }

    static func tokens(_ line: String, _ lang: Lang) -> [Token] {
        if lang == .plain || line.isEmpty || line.utf8.count > maxLine { return [Token(text: line, kind: .plain)] }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let hash = lang != .json && trimmed.hasPrefix("#")
        if hash || (lang == .code && trimmed.hasPrefix("//")) || (lang == .settings && trimmed.hasPrefix(";")) {
            return [Token(text: line, kind: .comment)]
        }
        if lang == .settings {
            if trimmed.hasPrefix("["), trimmed.hasSuffix("]") { return [Token(text: line, kind: .keyword)] }
            if let sign = line.firstIndex(of: "=") ?? line.firstIndex(of: ":") {
                let rest = line.index(after: sign)
                return [Token(text: String(line[..<rest]), kind: .key)] + (rest < line.endIndex ? scan(String(line[rest...]), lang) : [])
            }
        }
        return scan(line, lang)
    }

    private static func scan(_ line: String, _ lang: Lang) -> [Token] {
        let s = Array(line)
        var out: [Token] = []
        var i = 0
        var plain = 0
        func isWord(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }
        /// Everything up to `start` is plain; from there to `end`, a `kind`.
        func add(_ start: Int, _ end: Int, _ kind: Kind) {
            if start > plain { out.append(Token(text: String(s[plain..<start]), kind: .plain)) }
            out.append(Token(text: String(s[start..<end]), kind: kind))
            plain = end
        }
        while i < s.count {
            let c = s[i]
            let start = i
            let hash = c == "#" && (lang == .settings || lang == .shell) && (i == 0 || s[i - 1].isWhitespace)
            if hash || (c == "/" && lang == .code && i + 1 < s.count && s[i + 1] == "/") {
                add(start, s.count, .comment)
                return out
            }
            if c == "\"" || c == "'" {
                i += 1
                while i < s.count {
                    if s[i] == "\\" && i + 1 < s.count { i += 2; continue }
                    i += 1
                    if s[i - 1] == c { break }
                }
                var next = i
                while next < s.count && s[next].isWhitespace { next += 1 }
                add(start, i, lang == .json && next < s.count && s[next] == ":" ? .key : .string)
            } else if c.isNumber && (i == 0 || !isWord(s[i - 1])) {
                while i < s.count && (s[i].isNumber || s[i] == ".") { i += 1 }
                add(start, i, .number)
            } else if c.isLetter || c == "_" {
                while i < s.count && isWord(s[i]) { i += 1 }
                if keywords.contains(String(s[start..<i]).lowercased()) { add(start, i, .keyword) }
            } else {
                i += 1
            }
        }
        if plain < s.count { out.append(Token(text: String(s[plain...]), kind: .plain)) }
        return out
    }
}
