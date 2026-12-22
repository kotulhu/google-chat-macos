import Foundation

enum ChatSyncMode: String, CaseIterable {
    case polling, spaceEvents
    static let key = "chatSyncMode"
    static var current: Self {
        Self(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .polling
    }
    var activeInterval: TimeInterval { self == .spaceEvents ? 10 : 5 }
    var backgroundInterval: TimeInterval { self == .spaceEvents ? 60 : 30 }
}

/// One fixed time window across all pages. The next window overlaps slightly
/// to cover changes indexed just after a request. Never advance on HTTP errors.
struct EventWindow {
    var start: Date
    var end: Date?
    var token: String?
    var recent: Set<String> = []
    var current: Set<String> = []

    mutating func advance(_ page: SpaceEventPage, until: Date) {
        current.formUnion(page.ids)
        token = page.nextToken
        end = until
        if token == nil {
            start = until.addingTimeInterval(-15)
            recent = current
            current.removeAll()
            end = nil
        }
    }

    func request(base: String, space: String, until: Date) throws -> URLRequest {
        let types = ["message.v1.created", "message.v1.updated", "message.v1.deleted",
                     "reaction.v1.created", "reaction.v1.deleted"]
            .map { "eventTypes:\"google.workspace.chat.\($0)\"" }.joined(separator: " OR ")
        let iso = ISO8601DateFormatter()
        let filter = "startTime=\"\(iso.string(from: start))\" AND endTime=\"\(iso.string(from: until))\" AND (\(types))"
        var parts = URLComponents(string: "\(base)\(space)/spaceEvents")
        var items = [URLQueryItem(name: "filter", value: filter), URLQueryItem(name: "pageSize", value: "100")]
        if let token { items.append(URLQueryItem(name: "pageToken", value: token)) }
        parts?.queryItems = items
        guard let url = parts?.url else { throw URLError(.badURL) }
        return URLRequest(url: url)
    }
}

struct SpaceEventPage {
    var ids = Set<String>()
    var removed = Set<String>()
    var reactionTargets = Set<String>()
    var created = Set<String>()
    var nextToken: String?
    var messageData: Data

    init(data: Data, space: String, ignoring: Set<String>) throws {
        typealias Object = [String: Any]
        guard let root = try JSONSerialization.jsonObject(with: data) as? Object else {
            throw URLError(.cannotParseResponse)
        }
        nextToken = (root["nextPageToken"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        var rows = [String: Object]()
        let events = root["spaceEvents"] as? [Object] ?? []
        for event in events {
            guard let id = event["name"] as? String, let type = event["eventType"] as? String else {
                throw URLError(.cannotParseResponse)
            }
            guard ids.insert(id).inserted, !ignoring.contains(id) else { continue }
            let isReaction = type.hasPrefix("google.workspace.chat.reaction.")
            let kind = isReaction ? "reaction" : "message"
            guard let action = type.split(separator: ".").last.map(String.init) else { continue }
            let key = kind + action.prefix(1).uppercased() + action.dropFirst() + "EventData"
            guard let payload = event[key] as? Object else { throw URLError(.cannotParseResponse) }
            let entries = payload[kind + "s"] as? [Object] ?? [payload]
            for entry in entries {
                // A resource removed since the event can have an empty payload.
                guard let item = entry[kind] as? Object, let name = item["name"] as? String,
                      name.hasPrefix(space + "/messages/") else { continue }
                if isReaction {
                    if let range = name.range(of: "/reactions/") {
                        reactionTargets.insert(String(name[..<range.lowerBound]))
                    }
                } else if action.lowercased().hasSuffix("deleted") || item["deletionMetadata"] != nil {
                    removed.insert(name)
                    rows[name] = item
                } else if !removed.contains(name), item["createTime"] != nil {
                    if action.lowercased().hasSuffix("created") { created.insert(name) }
                    rows[name] = item
                }
            }
        }
        messageData = try JSONSerialization.data(withJSONObject: ["messages": Array(rows.values)])
    }
}

extension SpaceEventPage {
    func merging(_ updates: [String: Message], into rows: [Message]) -> [Message] {
        var existing = Set<String>()
        var result = rows.compactMap { row -> Message? in
            guard !removed.contains(row.id), existing.insert(row.id).inserted else { return nil }
            return updates[row.id] ?? row
        }
        // An edit to an unloaded historical row must not create a gap in the feed.
        for id in created where !existing.contains(id) && !removed.contains(id) {
            if let row = updates[id] { result.append(row) }
        }
        return result.sorted { ($0.timestamp, $0.id) > ($1.timestamp, $1.id) }
    }
}
