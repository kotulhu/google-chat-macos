import Foundation
import SwiftUI

private enum LinkParsing {
    static let linkDetector: NSDataDetector? = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue
    )
    static let htmlLinkRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"<a\s+href=["']([^"']+)["'][^>]*>(.*?)</a>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    static let mentionRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"<users/[^>]+>"#
    )
}

extension String {
    func attributedStringWithLinks(
        mentionDisplayNames: [String: String] = [:],
        linkFont: Font? = nil,
        linkColor: Color = .blue,
        formattedText: String? = nil
    ) -> AttributedString {
        let displayText = replacingMentions(with: mentionDisplayNames)
        var attributedString = AttributedString(displayText)
        displayText.highlightMentions(in: &attributedString, mentionDisplayNames: mentionDisplayNames)

        let applyLink: (inout AttributedString, Range<String.Index>, URL) -> Void = { attributed, range, url in
            guard let startIndex = AttributedString.Index(range.lowerBound, within: attributed),
                  let endIndex = AttributedString.Index(range.upperBound, within: attributed) else {
                return
            }
            let attributedRange = startIndex..<endIndex
            attributed[attributedRange].link = url
            attributed[attributedRange].foregroundColor = linkColor
            attributed[attributedRange].underlineStyle = .single
            if let linkFont {
                attributed[attributedRange].font = linkFont
            }
        }

        // 1. Ссылки, найденные NSDataDetector в обычном (очищенном) тексте.
        let nsRange = NSRange(location: 0, length: displayText.utf16.count)
        LinkParsing.linkDetector?.enumerateMatches(in: displayText, options: [], range: nsRange) { match, _, _ in
            guard let match = match, let url = match.url else { return }
            if let range = Range(match.range, in: displayText) {
                applyLink(&attributedString, range, url)
            }
        }

        // 2. Ссылки из исходного formattedText (до очистки от тегов).
        //    Google Chat хранит разметку в формате <a href="url">текст</a>;
        //    после очистки тегов URL может исчезнуть из plain text, поэтому
        //    извлекаем href из HTML и привязываем их к соответствующим фрагментам.
        if let formattedText {
            let formattedWithMentions = formattedText.replacingMentions(with: mentionDisplayNames)
            let htmlLinks = extractHtmlLinks(from: formattedWithMentions)
            for (url, linkText) in htmlLinks {
                if let range = displayText.range(of: linkText) {
                    applyLink(&attributedString, range, url)
                }
            }
        }

        return attributedString
    }

    /// Извлекает пары (URL, текст ссылки) из HTML-тегов <a href="...">...</a>.
    private func extractHtmlLinks(from html: String) -> [(url: URL, text: String)] {
        var result: [(url: URL, text: String)] = []
        guard let regex = LinkParsing.htmlLinkRegex else {
            return result
        }
        let nsRange = NSRange(location: 0, length: html.utf16.count)
        regex.enumerateMatches(in: html, options: [], range: nsRange) { match, _, _ in
            guard let match = match,
                  match.numberOfRanges >= 3,
                  let urlRange = Range(match.range(at: 1), in: html),
                  let textRange = Range(match.range(at: 2), in: html),
                  let url = URL(string: String(html[urlRange]))
            else {
                return
            }
            let linkText = String(html[textRange])
                .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !linkText.isEmpty else { return }
            result.append((url: url, text: linkText))
        }
        return result
    }

    private func replacingMentions(with mentionDisplayNames: [String: String]) -> String {
        guard !mentionDisplayNames.isEmpty else { return self }
        var result = self
        for (userId, displayName) in mentionDisplayNames.sorted(by: { $0.key.count > $1.key.count }) {
            let mention = "<\(userId)>"
            if result.contains(mention) {
                result = result.replacingOccurrences(of: mention, with: "@\(displayName)")
            }
        }
        return result
    }

    private func highlightMentions(in attributedString: inout AttributedString, mentionDisplayNames: [String: String]) {
        if let regex = LinkParsing.mentionRegex {
            let nsRange = NSRange(location: 0, length: utf16.count)
            regex.enumerateMatches(in: self, range: nsRange) { match, _, _ in
                guard let match, let range = Range(match.range, in: self),
                      let startIndex = AttributedString.Index(range.lowerBound, within: attributedString),
                      let endIndex = AttributedString.Index(range.upperBound, within: attributedString) else {
                    return
                }

                let attributedRange = startIndex..<endIndex
                attributedString[attributedRange].foregroundColor = .orange
                attributedString[attributedRange].font = .body.bold()
            }
        }

        for displayName in mentionDisplayNames.values {
            let mention = "@\(displayName)"
            guard let range = range(of: mention),
                  let startIndex = AttributedString.Index(range.lowerBound, within: attributedString),
                  let endIndex = AttributedString.Index(range.upperBound, within: attributedString) else {
                continue
            }

            let attributedRange = startIndex..<endIndex
            attributedString[attributedRange].foregroundColor = .orange
            attributedString[attributedRange].font = .body.bold()
        }
    }
}
