import Foundation

public enum AccountSlug {
    // Matches the bridge's pin_name, including Unicode case folding before the ASCII filter.
    public static func pinName(_ name: String) -> String {
        let slug = name.folding(options: .caseInsensitive, locale: nil).unicodeScalars
            .map { ("a"..."z").contains($0) || ("0"..."9").contains($0) ? String($0) : "-" }.joined()
            .split(separator: "-").joined(separator: "-")
        return slug.isEmpty ? "account" : slug
    }
}
