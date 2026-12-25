import Foundation

struct RSSItem {
    var title: String = ""
    var description: String = ""
    var guid: String?
    var pubDate: Date?
}

enum RSSParseError: Error, LocalizedError {
    case malformed(underlying: Error?)

    var errorDescription: String? {
        switch self {
        case .malformed(let underlying):
            return underlying?.localizedDescription ?? "Malformed RSS/Atom feed"
        }
    }
}

class RSSStatusParser: NSObject, XMLParserDelegate {
    private let data: Data
    private var items: [RSSItem] = []
    private var currentItem: RSSItem?
    private var currentElement = ""
    private var currentText = ""
    private var isInsideItem = false

    private static let dateFormatters: [DateFormatter] = {
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss Z",      // RFC 822, numeric offset (+0000)
            "EEE, dd MMM yyyy HH:mm:ss zzz",    // RFC 822, named zone (PST, UTC) — AWS style
            "yyyy-MM-dd'T'HH:mm:ssZ",           // ISO 8601
            "yyyy-MM-dd'T'HH:mm:ss.SSSZ",
        ]
        return formats.map { fmt in
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = fmt
            return df
        }
    }()

    init(data: Data) {
        self.data = data
    }

    func parse() throws -> [RSSItem] {
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        guard parser.parse() else {
            throw RSSParseError.malformed(underlying: parser.parserError)
        }
        return items
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName.lowercased()
        currentText = ""

        if currentElement == "item" || currentElement == "entry" {
            isInsideItem = true
            currentItem = RSSItem()
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    /// Status-page RSS feeds typically wrap descriptions in CDATA (they contain
    /// HTML). `XMLParser` delivers those here, NOT via `foundCharacters`.
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let text = String(data: CDATABlock, encoding: .utf8) {
            currentText += text
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let el = elementName.lowercased()
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        if isInsideItem {
            switch el {
            case "title": currentItem?.title = text
            case "description", "summary", "content": currentItem?.description = text
            case "guid", "id": currentItem?.guid = text
            case "pubdate", "published", "updated":
                for df in Self.dateFormatters {
                    if let date = df.date(from: text) {
                        currentItem?.pubDate = date
                        break
                    }
                }
            default: break
            }
        }

        if el == "item" || el == "entry" {
            if let item = currentItem {
                items.append(item)
            }
            isInsideItem = false
            currentItem = nil
        }
    }
}

/// Which event an RSS item belongs to. Most feeds post one item per incident,
/// keyed by guid. These don't:
/// - AWS posts one item per update, with guids like
///   `https://status.aws.amazon.com/#ec2-us-east-1_1772556000`. The part before
///   the time names the service and region, and is reused by later incidents.
/// - Google Cloud ids end in `<incident>.<update>`.
/// - Trimble Viewpoint guids are `/<incident>/<update>`.
/// - An item with no guid is known by its title and date, because feeds repeat
///   titles.
/// - xAI posts one item per affected product under one guid, told apart only by
///   the `[Product]` its title starts with.
struct RSSEventKey {
    let id: String
    var region: String?
    let isAWS: Bool
    /// True when a later incident can have the same id.
    var isReused: Bool { isAWS }
    /// True when the feed gives each incident a severity: AWS in the title, xAI
    /// in the text. In other feeds the status is guessed from words.
    let statesSeverity: Bool
    /// True when the feed always posts an incident's end, so one without is open.
    private var postsEveryEnd: Bool

    init(_ item: RSSItem, feed: String) {
        let isXAI = URL(string: feed)?.host == "status.x.ai"
        let awsPrefix = "https://status.aws.amazon.com/#"
        isAWS = item.guid?.hasPrefix(awsPrefix) == true
        statesSeverity = isAWS || isXAI
        postsEveryEnd = isAWS
        guard let guid = item.guid, !guid.isEmpty else {
            id = [item.title, item.pubDate?.ISO8601Format()].compactMap { $0 }.joined(separator: " ")
            return
        }
        if isAWS {
            let key = guid.dropFirst(awsPrefix.count)
                .replacingOccurrences(of: "_[0-9]+$", with: "", options: .regularExpression)
            id = key
            region = Self.awsRegion(in: key)
        } else if guid.hasPrefix("tag:status.cloud.google.com,"), let dot = guid.lastIndex(of: "."),
                  let feed = guid.range(of: ":feed:"), dot > feed.upperBound {
            id = String(guid[..<dot])
            postsEveryEnd = true
        } else if let incident = guid.range(of: "^/[0-9]+(?=/[0-9]+$)", options: .regularExpression) {
            id = String(guid[incident])
        } else if isXAI, let product = item.title.range(of: #"^\[[^\]]+\]"#, options: .regularExpression) {
            id = "\(guid) \(item.title[product])"
        } else {
            id = guid
        }
    }

    func status(of item: RSSItem) -> ComponentStatus {
        isAWS ? AWSStatus.status(ofTitle: item.title)
            : StatusManager.rssStatusHeuristic(title: item.title, description: item.description)
    }

    func saysEnded(_ item: RSSItem) -> Bool { status(of: item) == .operational }

    func saysOpen(_ item: RSSItem) -> Bool {
        !saysEnded(item) && (postsEveryEnd || StatusManager.rssStatesOpen(item.description) == true)
    }

    /// `multipleservices-me-central-1` → `me-central-1`;
    /// `ec2-us-gov-west-1` → `us-gov-west-1`; `route53` → nil.
    private static func awsRegion(in key: String) -> String? {
        let parts = key.split(separator: "-")
        guard parts.count >= 4, parts.last?.allSatisfy(\.isNumber) == true else { return nil }
        let length = parts[parts.count - 3] == "gov" ? 4 : 3
        guard parts.count > length else { return nil }
        return parts.suffix(length).joined(separator: "-")
    }
}
