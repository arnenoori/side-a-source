import Foundation

/// Error text can quote a request's headers, a git remote or a tool's output, so anything shaped like a key or token is
/// taken out before the text leaves the Mac. False positives cost a word; a miss costs a credential.
public enum Redact {
    public static let mark = "[redacted]"

    public static func secrets(_ text: String) -> String {
        var out = text
        // First, and whole: `PRIVATE_KEY=-----BEGIN …` would otherwise lose only its first word, and the rest no longer looks like a key.
        out.replace(privateKey) { _ in mark }
        out.replace(urlCredentials) { "\($0.scheme)\(mark)@" }
        // Basic, Token and Digest put the credential after a short word or across several parameters.
        out.replace(authorization) { "\($0.lead)\(mark)" }
        out.replace(bearer) { "\($0.lead)\(mark)" }
        out.replace(namedSecret) {
            "\($0.lead)\(mark)"
        }
        for pattern in tokens { out.replace(pattern) { _ in mark } }
        return out
    }

    nonisolated(unsafe) private static let privateKey = #/-----BEGIN [A-Z ]*PRIVATE KEY(?: BLOCK)?-----[\s\S]*?(?:-----END [A-Z ]*PRIVATE KEY(?: BLOCK)?-----|$)/#
    // The scheme has a limit because the search tries every letter as its start: without one, 20 KB of letters took 20 seconds.
    // Simple word boundaries: by default `\b` is Unicode's, which finds none after the `.` of `db.password` or the `:` of `git:ghp_…`.
    // And ASCII words: Chinese or Thai runs straight on into a key, with no space between.
    nonisolated(unsafe) private static let urlCredentials = #/(?<scheme>[a-zA-Z][a-zA-Z0-9+.-]{0,30}://)(?:[^/\s:@]+(?::[^/\s@]*)?|:[^/\s@]+)@/#
    /// A name can be the end of a longer one (`DB_PASSWORD`), and its quotes escaped, in JSON quoted inside JSON.
    nonisolated(unsafe) private static let authorization = #/(?i)(?<lead>\bauthorization\\*["']?\s*[:=]\s*\\*["']?)[^\r\n]+/#.wordBoundaryKind(.simple).asciiOnlyWordCharacters()
    nonisolated(unsafe) private static let bearer = #/(?i)(?<lead>\bbearer\s+)[A-Za-z0-9._~+\/=-]{12,}/#.wordBoundaryKind(.simple).asciiOnlyWordCharacters()
    /// What follows isn't the secret when it is the next setting's name, as in `db_secret:` with `password: …` on the line below.
    nonisolated(unsafe) private static let namedSecret = #/(?i)(?<lead>(?:\b|_)(?:api[_-]?key|x-api-key|access[_-]?key|secret[_-]?key|private[_-]?key|access[_-]?token|refresh[_-]?token|id[_-]?token|token|secret|client[_-]?secret|password|passwd|authorization)\\*["']?\s*[:=]\s*\\*["']?)(?![\w.-]*(?:key|token|secret|password|passwd|authorization)\\*["']?\s*[:=]\s)[^\s"',;}]{6,}/#.wordBoundaryKind(.simple).asciiOnlyWordCharacters()

    /// Shapes that are a secret wherever they appear.
    nonisolated(unsafe) private static let tokens: [Regex<Substring>] = [
        #/sk-ant-[A-Za-z0-9_-]{8,}/#,
        #/\bsk-(?:proj-|svcacct-)?[A-Za-z0-9_-]{20,}/#.wordBoundaryKind(.simple).asciiOnlyWordCharacters(),
        #/\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}/#.wordBoundaryKind(.simple).asciiOnlyWordCharacters(),
        #/\bgithub_pat_[A-Za-z0-9_]{20,}/#.wordBoundaryKind(.simple).asciiOnlyWordCharacters(),
        #/\bglpat-[A-Za-z0-9_-]{20,}/#.wordBoundaryKind(.simple).asciiOnlyWordCharacters(),
        #/\bxox[abprs]-[A-Za-z0-9-]{10,}/#.wordBoundaryKind(.simple).asciiOnlyWordCharacters(),
        #/\b(?:AKIA|ASIA)[0-9A-Z]{16}\b/#.wordBoundaryKind(.simple).asciiOnlyWordCharacters(),
        #/\b(?:sk|rk)_(?:live|test)_[A-Za-z0-9]{10,}/#.wordBoundaryKind(.simple).asciiOnlyWordCharacters(),
        #/\bAIza[0-9A-Za-z_-]{35}/#.wordBoundaryKind(.simple).asciiOnlyWordCharacters(),
        #/\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}/#.wordBoundaryKind(.simple).asciiOnlyWordCharacters(),
    ]
}
