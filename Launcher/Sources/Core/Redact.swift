import Foundation

/// What may be a password, key or token in the user's words, replaced before they go to the gateway. The patterns
/// keep links and file paths, which say which project the prompt means.
nonisolated enum Redact {
    static let hidden = "[redacted]"

    /// The first 20,000 characters of `text`, more than any request sends, so a long paste can't hold one up.
    static func secrets(_ text: String) -> String {
        let text = String(text.prefix(20_000))
        let open = privateKey.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: hidden)
        let whole = login.stringByReplacingMatches(in: open, range: NSRange(open.startIndex..., in: open), withTemplate: "$1://" + hidden + "@")
        let named = unfinished.stringByReplacingMatches(in: whole, range: NSRange(whole.startIndex..., in: whole), withTemplate: "$1://" + hidden)
        var out = "", from = named.startIndex
        for match in secret.matches(in: named, range: NSRange(named.startIndex..., in: named)) {
            guard let range = Range(match.range, in: named) else { continue }
            // A file path can be as long and as mixed as a key; its parts are short.
            let parts = named[range].split(separator: "/", omittingEmptySubsequences: false)
            if match.range(withName: "long").location != NSNotFound, parts.count > 1, parts.allSatisfy({ $0.count < 24 }) { continue }
            out += named[from..<range.lowerBound] + hidden
            from = range.upperBound
        }
        return out + named[from...]
    }

    /// A private key's whole block, or all that's left when its end is missing. Its lines are too short to look like keys.
    private static let privateKey = try! NSRegularExpression(
        pattern: #"(?i)-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----(?:[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----|[\s\S]*)"#)

    /// Everything from a URL's :// to its last @.
    private static let login = try! NSRegularExpression(pattern: #"(?i)\b([a-z][a-z0-9+.-]*)://\S*@"#)

    /// A URL's login before its @ is typed. A port stays: a number after a web address, a host with a
    /// dot or localhost, or before a path.
    private static let unfinished = try! NSRegularExpression(
        pattern: #"(?i)\b(?!(?:(?:http|ws)s?://[^\s/:?#]*|[a-z][a-z0-9+.-]{0,30}://(?:localhost|[^\s/:?#]*\.[^\s/:?#]*|[^\s/:?#]*(?=:[0-9]{1,5}/))):[0-9]{1,5}(?=[/?#"'`]|[),;.\]}>]*(?:["'`\s]|$)))([a-z][a-z0-9+.-]{0,30})://[^\s/:?#@\[]*:[^\s/]\S*"#)

    /// A name that says its value is secret. Its length has a limit, since "a-a-a-…" took minutes without one.
    private static let label = #"\b[\w.-]{0,64}(?:password|passwd|passphrase|secret|token|api[_-]?key|access[_-]?key|private[_-]?key|"#
        + #"auth|authorization|credentials?|cookie|session[_-]?id|key)[\w.-]{0,64}["']?\s*"#

    private static let secret = try! NSRegularExpression(pattern: "(?i)" + [
        label + #"[:=]\s*(?:"(?:(?:\\.|[^"\\\n]){3,}|[^"\n]{3,})"|'(?:(?:\\.|[^'\\\n]){3,}|[^'\n]{3,})')"#,
        // A quote that isn't closed yet, to the end of its line.
        label + #"[:=]\s*(?:"[^"\n]{3,}|'[^'\n]{3,})(?=\n|$)"#,
        label + #"[:=]\s*["']?(?:bearer|basic)\s+[^\s"',;}\]]{3,}"#,
        label + #"=\s*[^\s"',;}\]]{3,}"#,
        label + #":\s*(?:(?=[^\s"',;}\]]*[0-9/+_=.@#$%\^\&*!\-])[^\s"',;}\]]{4,}|[^\s"',;}\]]{16,})"#,
        // A password can be one plain word, so any value after these names goes.
        #"\b[\w.-]{0,64}(?:password|passwd|passphrase|pwd)["']?\s*:\s*[^\s"',;}\]]{4,}"#,
        #"\b(?:bearer|basic)\s+[a-z0-9._~+/=\-]{8,}"#,
        #"\b(?:token|password|passwd|secret|api[_-]?key)\s+(?=[^\s"',;]*[0-9])(?=[^\s"',;]*[a-z])[^\s"',;]{8,}"#,
        #"\b(?:sk|pk|rk)[-_](?:live|test|proj|ant)?[-_]?[a-z0-9_\-]{8,}"#,
        #"\b(?:ghp|gho|ghu|ghs|ghr|github_pat|glpat|xox[abposr]|AKIA|ASIA|AIza)[a-z0-9_\-]{8,}"#,
        #"\beyJ[a-z0-9_\-]{10,}\.[a-z0-9_\-]{6,}(?:\.[a-z0-9_\-]+)?"#,
        #"\b[0-9a-f]{32,}\b"#,
        #"(?<long>(?<![a-z0-9+/_\-])(?=[a-z0-9+/_\-]*[0-9])(?=[a-z0-9+/_\-]*[a-z])[a-z0-9+/_\-]{32,}={0,2})"#,
    ].joined(separator: "|"))
}
