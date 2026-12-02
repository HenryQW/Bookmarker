import Foundation
import BookmarkerCore

struct CleanupRule: Codable, Identifiable, Equatable {
    enum Field: String, Codable, CaseIterable, Identifiable {
        case domain, title, path, regex
        var id: String { rawValue }
    }
    var id = UUID()
    var enabled = true
    var field: Field = .domain
    var pattern = ""
    var folderGUID = ""

    func matcher() -> (ChromeItem) -> Bool {
        let expression = field == .regex ? try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) : nil
        let domain = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return { item in
            guard self.enabled, item.kind == .bookmark, !domain.isEmpty, let url = item.url else { return false }
            switch self.field {
            case .domain:
                guard let host = URLComponents(string: url)?.host?.lowercased() else { return false }
                return host == domain || host.hasSuffix("." + domain)
            case .title:
                return item.title.localizedCaseInsensitiveContains(self.pattern)
            case .path:
                guard let path = URLComponents(string: url)?.percentEncodedPath else { return false }
                return path.hasPrefix(self.pattern)
            case .regex:
                return expression?.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil
            }
        }
    }

    func matches(_ item: ChromeItem) -> Bool { matcher()(item) }

    var validPattern: Bool {
        guard !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return field != .regex || (try? NSRegularExpression(pattern: pattern)) != nil
    }
}

struct CleanupDuplicate: Identifiable {
    let id: String
    let items: [ChromeItem]
}

struct CleanupOptions: Equatable {
    var stripTracking = false
    var cleanTitles = false
    var applyRules = false
    var removedGUIDs: Set<String> = []
    var titles: [String: String] = [:]
}

enum CleanupTools {
    // Leave URLs with recognized signing and authentication parameters byte-for-byte intact.
    static func stripTracking(_ url: String) -> String {
        guard let components = URLComponents(string: url),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              components.host != nil, let query = components.percentEncodedQuery else { return url }
        let parts = query.split(separator: "&", omittingEmptySubsequences: false)
        let names = parts.map { part -> String in
            let raw = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            return (raw.removingPercentEncoding ?? raw).lowercased()
        }
        let sensitive = ["sign", "sig", "token", "auth", "key", "credential", "expires", "expiry", "policy", "hmac", "hash", "secret", "session", "jwt", "oauth", "saml", "assertion", "ticket", "state", "code", "x-amz-", "x-goog-", "x-ms-"]
        let sensitiveNames: Set<String> = ["exp", "se", "sp", "st", "mac"]
        guard !names.contains(where: { name in sensitiveNames.contains(name) || sensitive.contains(where: { name.contains($0) }) }) else { return url }
        let tracking: Set<String> = ["fbclid", "gclid", "dclid", "msclkid", "mc_cid", "mc_eid", "igshid", "yclid"]
        let kept = zip(parts, names).filter { !($0.1.hasPrefix("utm_") || tracking.contains($0.1)) }.map { String($0.0) }
        guard kept.count != parts.count else { return url }
        // Work on the original string to avoid normalizing escapes, ports, or fragments.
        guard let question = url.firstIndex(of: "?"), url[..<question].firstIndex(of: "#") == nil else { return url }
        let fragment = url[question...].firstIndex(of: "#").map { String(url[$0...]) } ?? ""
        return String(url[..<question]) + (kept.isEmpty ? "" : "?" + kept.joined(separator: "&")) + fragment
    }

    static func cleanTitle(_ title: String) -> String {
        var value = title.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !value.isEmpty else { return title }
        // Keep a single copy of an identical trailing site label.
        for separator in [" | ", " - ", " · ", " — ", " – "] {
            var parts = value.components(separatedBy: separator)
            while parts.count >= 2, let last = parts.last, !last.isEmpty,
                  parts[parts.count - 2].caseInsensitiveCompare(last) == .orderedSame {
                parts.removeLast()
            }
            value = parts.joined(separator: separator)
        }
        return value
    }

    static func duplicates(_ items: [ChromeItem]) -> [CleanupDuplicate] {
        let bookmarks = items.filter { $0.kind == .bookmark && $0.url != nil }
        let groups = Dictionary(grouping: bookmarks, by: { stripTracking($0.url!) })
        return groups.filter { $0.value.count > 1 }.map { CleanupDuplicate(id: $0.key, items: $0.value) }
            .sorted { $0.id < $1.id }
    }

    static func validationError(_ items: [ChromeItem]) -> String? {
        do {
            try SyncPlanner.validateChrome(items)
            return nil
        } catch { return "The library is invalid: \(error)" }
    }

    static func result(items: [ChromeItem], rules: [CleanupRule], options: CleanupOptions) -> [ChromeItem] {
        let folders = Set(items.filter { $0.kind == .folder }.map(\.guid))
        let applicable = rules.filter { $0.enabled && $0.validPattern && folders.contains($0.folderGUID) }
            .map { (rule: $0, matches: $0.matcher()) }
        let original = Dictionary(items.map { ($0.guid, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [ChromeItem] = []
        for var item in items {
            if item.kind == .bookmark {
                if options.removedGUIDs.contains(item.guid) { continue }
                if options.stripTracking, let url = item.url { item.url = stripTracking(url) }
                if options.cleanTitles { item.title = cleanTitle(item.title) }
                if let title = options.titles[item.guid] { item.title = title }
                // Rules match the original library, so toggling cleanup does not change the destination.
                if options.applyRules, let source = original[item.guid],
                   let match = applicable.first(where: { $0.matches(source) }) { item.parentGUID = match.rule.folderGUID }
            }
            result.append(item)
        }
        // Preserve existing sibling order; moved bookmarks append in source order.
        let groups = Dictionary(grouping: result.indices, by: { result[$0].parentGUID ?? "" })
        for indexes in groups.values {
            let ordered = indexes.sorted { a, b in
                let x = result[a], y = result[b]
                let xMoved = original[x.guid]?.parentGUID != x.parentGUID
                let yMoved = original[y.guid]?.parentGUID != y.parentGUID
                if xMoved != yMoved { return !xMoved }
                if !xMoved && x.index != y.index { return x.index < y.index }
                return a < b
            }
            for (index, position) in ordered.enumerated() { result[position].index = index }
        }
        return result
    }
}
