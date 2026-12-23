import Foundation

/// Finds the images a web page asks for, from its HTML and stylesheets. Pure text work: no network and no
/// web view, so an image that only a script adds to the page can't be found.
public enum PageImageExtractor: Sendable {

    /// Image addresses in page order, without repeats. An `<img>` or `<picture>` with several sizes
    /// counts once, at its largest: that's the copy a big or Retina screen downloads.
    public static func imageURLs(inHTML html: String, pageURL: URL) -> [URL] {
        let base = baseURL(inHTML: html, pageURL: pageURL)
        let markup = removing(#"<!--.*?-->"#, from: html)
        let visible = removing(#"<script\b[^>]*>.*?</script\s*>"#, from: markup)

        var found: [String] = []
        // Inside <picture>, the <source>s are alternatives to the <img>, not extra images.
        let picturePattern = #"<picture\b[^>]*>.*?</picture\s*>"#
        for picture in matches(picturePattern, in: visible) {
            if let url = pictureImage(picture) { found.append(url) }
        }
        let rest = removing(picturePattern, from: visible)

        for tag in matches(#"<(?:img|video|link)\b(?:[^>"']|"[^"]*"|'[^']*')*>"#, in: rest) {
            let attrs = attributes(ofTag: tag)
            switch tagName(tag) {
            case "img":
                if let url = imageAddress(attrs) { found.append(url) }
            case "video":
                if let poster = attrs["poster"] { found.append(poster) }
            default:
                guard attrs["rel"]?.lowercased() == "preload", attrs["as"]?.lowercased() == "image" else { continue }
                if let url = largestInSrcset(attrs["imagesrcset"]) ?? attrs["href"] { found.append(url) }
            }
        }

        for style in matches(#"\sstyle\s*=\s*(?:"[^"]*"|'[^']*')"#, in: visible) {
            found.append(contentsOf: cssImageAddresses(decodeEntities(style)))
        }
        var urls = resolve(found, against: base)

        let names = namesUsed(inHTML: visible)
        for block in matches(#"<style\b[^>]*>.*?</style\s*>"#, in: visible) {
            urls.append(contentsOf: imageURLs(inCSS: block, stylesheetURL: base, usedNames: names))
        }

        // Pages drawn by script have no image tags, but often carry their data in the page.
        if urls.isEmpty {
            urls = resolve(imageAddressesInScripts(markup), against: base)
        }
        return unique(urls)
    }

    /// Stylesheets the page links to, in order.
    public static func stylesheetURLs(inHTML html: String, pageURL: URL) -> [URL] {
        let base = baseURL(inHTML: html, pageURL: pageURL)
        let markup = removing(#"<!--.*?-->"#, from: html)
        let hrefs = matches(#"<link\b(?:[^>"']|"[^"]*"|'[^']*')*>"#, in: markup).compactMap { tag -> String? in
            let attrs = attributes(ofTag: tag)
            let rel = attrs["rel"]?.lowercased().split(whereSeparator: \.isWhitespace) ?? []
            guard rel.contains("stylesheet"), !rel.contains("alternate"), attrs["media"]?.lowercased() != "print" else { return nil }
            return attrs["href"]
        }
        return unique(resolve(hrefs, against: base))
    }

    /// Background images from a stylesheet. One stylesheet usually serves a whole site, so a rule
    /// only counts when every class and id in one of its selectors appears on the page.
    public static func imageURLs(inCSS css: String, stylesheetURL: URL, usedNames: Set<String>) -> [URL] {
        let clean = removing(#"/\*.*?\*/"#, from: css)
        var found: [String] = []
        // Innermost `selector { … }` blocks, so rules inside @media are read too.
        for rule in groups(#"([^{}]*)\{([^{}]*)\}"#, in: clean) where rule[1].range(of: "url(", options: .caseInsensitive) != nil {
            let selector = rule[0].split(separator: ";").last.map(String.init) ?? rule[0]
            guard !selector.contains("@font-face"), selectorCanMatch(selector, usedNames: usedNames) else { continue }
            found.append(contentsOf: cssImageAddresses(rule[1]))
        }
        return unique(resolve(found, against: stylesheetURL))
    }

    /// Every class and id on the page, for ``imageURLs(inCSS:stylesheetURL:usedNames:)``.
    public static func namesUsed(inHTML html: String) -> Set<String> {
        var names = Set<String>()
        for m in groups(#"\s(?:class|id)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#, in: html) {
            for value in m { names.formUnion(value.split(whereSeparator: \.isWhitespace).map(String.init)) }
        }
        return names
    }

    /// A file name (without extension) for an image address. Image resizers such as Next.js hide the
    /// real address in a query value: `/_next/image?url=%2Fhero.jpg&w=3840` gives `hero`.
    public static func suggestedName(for url: URL) -> String {
        var last = url.lastPathComponent
        if (last as NSString).pathExtension.isEmpty,
           let inner = URLComponents(url: url, resolvingAgainstBaseURL: true)?.queryItems?
               .first(where: { ["url", "src", "image"].contains($0.name.lowercased()) })?.value,
           let name = inner.split(separator: "?").first?.split(separator: "/").last {
            last = String(name)
        }
        let stem = (last == "/" ? "" : last.removingPercentEncoding ?? last).replacingOccurrences(of: "/", with: "-")
        let name = (stem as NSString).deletingPathExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return name.isEmpty ? "image" : String(name.prefix(120))
    }

    /// One name per address. Portfolio pages often have a `gallery-01.jpg` in every project, so a
    /// name used by different pictures gets its folder in front: `throne-gallery-01`.
    public static func suggestedNames(for urls: [URL]) -> [String] {
        let names = urls.map(suggestedName(for:))
        var pictures: [String: Set<String>] = [:]
        for (url, name) in zip(urls, names) { pictures[name, default: []].insert(variantKey(for: url)) }
        return zip(urls, names).map { url, name in
            let folder = url.deletingLastPathComponent().lastPathComponent.replacingOccurrences(of: "/", with: "")
            guard pictures[name, default: []].count > 1, !folder.isEmpty, !folder.contains("=") else { return name }
            return "\(folder)-\(name)"
        }
    }

    /// Same key for the sizes of one picture that site builders make (`hero-500w.jpg`, `hero-p-800.jpg`,
    /// `hero-300x200.jpg`, `hero@2x.jpg`, `hero.jpg?w=800`) or Cloudflare
    /// does (`/cdn-cgi/image/width=320/hero.jpg`), so a list can show it once. The folder
    /// stays part of the key: two projects can each have a `gallery-01.jpg`.
    public static func variantKey(for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        var stem = url.deletingPathExtension().absoluteString
        if let query = stem.firstIndex(of: "?") { stem = String(stem[..<query]) }
        stem = stem.replacingOccurrences(of: #"/cdn-cgi/image/[^/]+/"#, with: "/", options: .regularExpression)
        if let re = regex(#"(?:-p-\d{3,4}|[-_]\d{2,5}x\d{2,5}|[-_]\d{3,4}w|@\dx)$"#) {
            stem = re.stringByReplacingMatches(in: stem, range: NSRange(location: 0, length: (stem as NSString).length), withTemplate: "")
        }
        let sizing: Set<String> = ["w", "h", "q", "width", "height", "quality", "dpr"]
        let query = (URLComponents(url: url, resolvingAgainstBaseURL: true)?.queryItems ?? [])
            .filter { !sizing.contains($0.name.lowercased()) }
            .map { "\($0.name)=\($0.value ?? "")" }
        return ([stem, ext] + query).joined(separator: "|")
    }

    /// Addresses on this Mac or the local network. A public page has no business pointing Dinky at those.
    public static func isLocalAddress(_ url: URL) -> Bool {
        guard let host = url.host()?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")) else { return true }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") { return true }
        if host.contains(":") {
            return host == "::1" || host == "::" || host.hasPrefix("fe8") || host.hasPrefix("fc")
                || host.hasPrefix("fd") || host.hasPrefix("::ffff:")
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard parts.count == 4, let a = parts[0], let b = parts[1], parts[2] != nil, parts[3] != nil else { return false }
        return a == 0 || a == 10 || a == 127 || (a == 169 && b == 254)
            || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
    }

    // MARK: - Tags

    private static func pictureImage(_ picture: String) -> String? {
        let tags = matches(#"<(?:source|img)\b(?:[^>"']|"[^"]*"|'[^']*')*>"#, in: picture)
        // The first <source> without a media condition is what a modern browser picks.
        for tag in tags where tagName(tag) == "source" {
            let attrs = attributes(ofTag: tag)
            if let media = attrs["media"]?.lowercased(), !media.contains("min-width") { continue }
            if let url = largestInSrcset(attrs["srcset"] ?? attrs["data-srcset"]) { return url }
        }
        return tags.first { tagName($0) == "img" }.flatMap { imageAddress(attributes(ofTag: $0)) }
    }

    private static func imageAddress(_ attrs: [String: String]) -> String? {
        if let url = largestInSrcset(attrs["srcset"]) ?? largestInSrcset(attrs["data-srcset"]) { return url }
        // Lazy-loaded images keep the real address here and a placeholder in `src`.
        for key in ["data-src", "data-lazy-src", "data-original", "data-lazy", "src"] {
            if let value = attrs[key], !value.isEmpty, !value.hasPrefix("data:") { return value }
        }
        return nil
    }

    /// Largest candidate by its `w` or `x` descriptor, or nil for an empty or `data:`-only list.
    static func largestInSrcset(_ srcset: String?) -> String? {
        guard let srcset else { return nil }
        var best: (url: String, size: Double)?
        var rest = Substring(srcset)
        while true {
            rest = rest.drop { $0.isWhitespace || $0 == "," }
            guard !rest.isEmpty else { break }
            // An address runs to the next space, so commas inside it (Cloudinary) are safe.
            var url = rest.prefix { !$0.isWhitespace }
            rest = rest.dropFirst(url.count)
            var size = 1.0
            if url.hasSuffix(",") {
                while url.hasSuffix(",") { url = url.dropLast() }
            } else {
                let descriptor = rest.prefix { $0 != "," }
                rest = rest.dropFirst(descriptor.count)
                size = descriptor.split(whereSeparator: \.isWhitespace).first.flatMap { Double($0.dropLast()) } ?? 1
            }
            guard !url.isEmpty, !url.hasPrefix("data:") else { continue }
            if best == nil || size > best!.size { best = (String(url), size) }
        }
        return best?.url
    }

    private static func tagName(_ tag: String) -> String {
        String(tag.dropFirst().prefix { $0.isLetter }).lowercased()
    }

    private static func attributes(ofTag tag: String) -> [String: String] {
        var attrs: [String: String] = [:]
        for m in groups(#"([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#, in: tag) {
            let key = m[0].lowercased()
            guard attrs[key] == nil else { continue }
            attrs[key] = decodeEntities(m[1] + m[2] + m[3]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return attrs
    }

    private static func baseURL(inHTML html: String, pageURL: URL) -> URL {
        guard let tag = matches(#"<base\b[^>]*>"#, in: html).first,
              let href = attributes(ofTag: tag)["href"],
              let url = URL(string: href, relativeTo: pageURL)?.absoluteURL else { return pageURL }
        return url
    }

    // MARK: - CSS and scripts

    private static func cssImageAddresses(_ css: String) -> [String] {
        groups(#"url\(\s*(?:"([^"]*)"|'([^']*)'|([^)"'\s]+))\s*\)"#, in: css)
            .map { $0.joined() }
            .filter { address in
                guard !address.isEmpty, !address.hasPrefix("data:"), !address.hasPrefix("#") else { return false }
                let path = address.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? address
                return !["woff", "woff2", "ttf", "otf", "eot", "css"].contains((path as NSString).pathExtension.lowercased())
            }
    }

    private static func selectorCanMatch(_ selectorList: String, usedNames: Set<String>) -> Bool {
        selectorList.split(separator: ",").contains { selector in
            // `:not(.x)` names something that must be absent; ignore what's in parentheses.
            let plain = removing(#"\([^)]*\)"#, from: String(selector))
            return groups(#"[.#]((?:[-\w]|\\.|[^\x00-\x7F])+)"#, in: plain)
                .allSatisfy { usedNames.contains($0[0].replacingOccurrences(of: "\\", with: "")) }
        }
    }

    private static func imageAddressesInScripts(_ html: String) -> [String] {
        matches(#"<script\b[^>]*>.*?</script\s*>"#, in: html).flatMap { script in
            let text = script
                .replacingOccurrences(of: "\\/", with: "/")
                .replacingOccurrences(of: "\\u002F", with: "/", options: .caseInsensitive)
                .replacingOccurrences(of: "\\u0026", with: "&")
            return groups(#"["']((?:https?:)?/[^"'\s\\<>]+?\.(?:jpe?g|png|webp|avif|gif)(?:\?[^"'\s\\<>]*)?)["']"#, in: text).map { $0[0] }
        }
    }

    // MARK: - Helpers

    private static func resolve(_ addresses: [String], against base: URL) -> [URL] {
        addresses.compactMap { raw in
            let address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !address.isEmpty,
                  let url = URL(string: address, relativeTo: base)?.absoluteURL,
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  url.pathExtension.lowercased() != "svg" else { return nil }
            // `#fragment` never reaches the server; without this one image could be listed twice.
            guard url.fragment() != nil, var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return url }
            parts.fragment = nil
            return parts.url
        }
    }

    private static func unique(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.absoluteString).inserted }
    }

    private static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        return s.replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#34;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x27;", with: "'", options: .caseInsensitive)
            .replacingOccurrences(of: "&#x2F;", with: "/", options: .caseInsensitive)
            .replacingOccurrences(of: "&#038;", with: "&")
            .replacingOccurrences(of: "&#38;", with: "&")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
    }

    private static func matches(_ pattern: String, in text: String) -> [String] {
        guard let re = regex(pattern) else { return [] }
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    /// Capture groups of every match; a group that took no part is an empty string.
    private static func groups(_ pattern: String, in text: String) -> [[String]] {
        guard let re = regex(pattern) else { return [] }
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
            (1..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
        }
    }

    private static func removing(_ pattern: String, from text: String) -> String {
        guard let re = regex(pattern) else { return text }
        return re.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: " ")
    }
}
