import SwiftUI

struct PictureViewport {
    private(set) var zoom: CGFloat = 1
    private(set) var offset = CGPoint.zero
    private var fitted = CGSize.zero
    private var center = CGPoint.zero

    var frame: CGRect {
        let width = fitted.width * zoom
        let height = fitted.height * zoom
        return CGRect(x: center.x + offset.x - width / 2, y: center.y + offset.y - height / 2,
                      width: width, height: height)
    }

    mutating func resize(image: CGSize, viewport: CGSize) {
        guard viewport.width > 0, viewport.height > 0, image.width > 0, image.height > 0 else { return }
        let fit = min(viewport.width / image.width, viewport.height / image.height)
        let size = CGSize(width: image.width * fit, height: image.height * fit)
        if fitted.width > 0 && fitted.height > 0 {
            offset.x *= size.width / fitted.width
            offset.y *= size.height / fitted.height
        }
        fitted = size
        center = CGPoint(x: viewport.width / 2, y: viewport.height / 2)
        constrain()
    }

    mutating func scale(to value: CGFloat, around point: CGPoint? = nil) {
        let next = min(8, max(1, value))
        guard next != zoom else { return }
        let anchor = point ?? center
        // Keep the same image pixel beneath the pointer until a border is reached.
        let delta = next / zoom - 1
        offset.x += (center.x + offset.x - anchor.x) * delta
        offset.y += (center.y + offset.y - anchor.y) * delta
        zoom = next
        constrain()
    }

    mutating func pan(dx: CGFloat, dy: CGFloat) {
        offset.x += dx
        offset.y += dy
        constrain()
    }

    private mutating func constrain() {
        let x = max(0, fitted.width * zoom / 2 - center.x)
        let y = max(0, fitted.height * zoom / 2 - center.y)
        offset.x = min(x, max(-x, offset.x))
        offset.y = min(y, max(-y, offset.y))
    }
}

struct PictureCanvas: NSViewRepresentable {
    let image: NSImage
    @Binding var zoom: CGFloat

    func makeNSView(context: Context) -> CanvasView { CanvasView() }

    func updateNSView(_ view: CanvasView, context: Context) {
        view.zoomChanged = { zoom = $0 }
        view.update(image: image, zoom: zoom)
    }

    final class CanvasView: NSView {
        var zoomChanged: (CGFloat) -> Void = { _ in }
        private var picture: NSImage?
        private var viewport = PictureViewport()
        private var dragPoint: CGPoint?

        func update(image: NSImage, zoom: CGFloat) {
            if picture !== image {
                picture = image
                viewport.resize(image: image.size, viewport: bounds.size)
                needsDisplay = true
            }
            scale(to: zoom)
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            if let picture { viewport.resize(image: picture.size, viewport: bounds.size) }
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            NSGraphicsContext.current?.imageInterpolation = .high
            picture?.draw(in: viewport.frame, from: .zero, operation: .sourceOver, fraction: 1)
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            if viewport.zoom > 1 {
                addCursorRect(bounds, cursor: dragPoint == nil ? .openHand : .closedHand)
            }
        }

        private func scale(to value: CGFloat, event: NSEvent? = nil) {
            let previous = viewport.zoom
            viewport.scale(to: value, around: event.map { convert($0.locationInWindow, from: nil) })
            guard viewport.zoom != previous else { return }
            if viewport.zoom == 1 { dragPoint = nil }
            window?.invalidateCursorRects(for: self)
            needsDisplay = true
            if event != nil { zoomChanged(viewport.zoom) }
        }

        override func scrollWheel(with event: NSEvent) {
            let delta = event.scrollingDeltaY * (event.isDirectionInvertedFromDevice ? -1 : 1)
            let step: CGFloat = event.hasPreciseScrollingDeltas ? 0.008 : 0.16
            scale(to: viewport.zoom * exp(min(0.5, max(-0.5, delta * step))), event: event)
        }

        override func magnify(with event: NSEvent) {
            scale(to: viewport.zoom * (1 + event.magnification), event: event)
        }

        override func mouseDown(with event: NSEvent) {
            guard viewport.zoom > 1 else { return }
            dragPoint = convert(event.locationInWindow, from: nil)
            window?.invalidateCursorRects(for: self)
            NSCursor.closedHand.set()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let last = dragPoint else { return }
            let point = convert(event.locationInWindow, from: nil)
            viewport.pan(dx: point.x - last.x, dy: point.y - last.y)
            dragPoint = point
            needsDisplay = true
        }

        override func mouseUp(with event: NSEvent) {
            guard dragPoint != nil else { return }
            dragPoint = nil
            window?.invalidateCursorRects(for: self)
        }
    }
}
