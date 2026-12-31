/// Feed storage order is newest first. Trim the side opposite the page being read.
enum FeedWindow {
    static let limit = 1000

    static func latest<T>(_ rows: [T]) -> [T] {
        rows.count <= limit ? rows : Array(rows.prefix(limit))
    }

    static func previous<T: Identifiable>(_ rows: [T], page: [T]) -> (rows: [T], added: Int, displaced: Bool) {
        var seen = Set(rows.map(\.id))
        let additions = page.filter { seen.insert($0.id).inserted }
        let combined = rows + additions
        return (Array(combined.suffix(limit)), additions.count, combined.count > limit)
    }
}
