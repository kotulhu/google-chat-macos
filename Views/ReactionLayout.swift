import SwiftUI

/// Measure whole buttons, including their counts. Each line aligns independently.
struct ReactionLayout: Layout {
    let trailing: Bool
    var spacing: CGFloat = 6

    struct Line {
        var range: Range<Int>
        var width: CGFloat
        var height: CGFloat
    }

    func lines(for sizes: [CGSize], width: CGFloat) -> [Line] {
        var rows: [Line] = []
        for (index, size) in sizes.enumerated() {
            if let last = rows.last, last.width + spacing + size.width <= width {
                rows[rows.count - 1] = Line(range: last.range.lowerBound..<(index + 1),
                                            width: last.width + spacing + size.width,
                                            height: max(last.height, size.height))
            } else {
                rows.append(Line(range: index..<(index + 1), width: size.width, height: size.height))
            }
        }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = lines(for: subviews.map { $0.sizeThatFits(.unspecified) }, width: proposal.width ?? .infinity)
        return CGSize(width: rows.map(\.width).max() ?? 0,
                      height: rows.reduce(0) { $0 + $1.height } + CGFloat(max(0, rows.count - 1)) * spacing)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        var y = bounds.minY
        for row in lines(for: sizes, width: bounds.width) {
            var x = trailing ? bounds.maxX - row.width : bounds.minX
            for index in row.range {
                subviews[index].place(at: CGPoint(x: x, y: y + row.height / 2),
                                      anchor: .leading, proposal: ProposedViewSize(sizes[index]))
                x += sizes[index].width + spacing
            }
            y += row.height + spacing
        }
    }
}
