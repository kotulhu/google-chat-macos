import Foundation

struct MessagePin: Decodable, Identifiable, Equatable {
    let name: String
    let message: String
    var id: String { name }
}

struct MessagePinPage: Decodable {
    let messagePins: [MessagePin]?
    let nextPageToken: String?
}

struct PinCache {
    static let minutesKey = "messagePins.cacheMinutes"
    static let defaultMinutes = 10
    var items: [MessagePin] = []
    var details: [String: Message] = [:]
    var fetched: Date?
    var busy = false
    var error: String?

    func remaining(minutes: Int, now: Date = Date()) -> TimeInterval {
        guard let fetched, now >= fetched else { return 0 }
        return max(0, Double(max(1, minutes)) * 60 - now.timeIntervalSince(fetched))
    }

    mutating func replace(_ pins: [MessagePin], at now: Date = Date()) {
        var seen = Set<String>()
        items = pins.filter { seen.insert($0.message).inserted }
        details.removeAll()
        fetched = now
        error = nil
    }

    mutating func remove(_ id: String) {
        items.removeAll { $0.message == id }
        details[id] = nil
    }
}
