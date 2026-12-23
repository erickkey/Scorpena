import SwiftUI

/// The marks, the playhead, the pointer and the graduations all use source time.
struct TimelineRuler {
    let visible: ClosedRange<Double>
    let width: CGFloat
    static let inset: CGFloat = 6
    static let rowHeight: CGFloat = 26
    static let height = 2 * rowHeight
    var usable: CGFloat { max(1, width - 2 * Self.inset) }
    var scale: CGFloat { usable / max(0.001, visible.upperBound - visible.lowerBound) }

    func x(_ time: Double) -> CGFloat {
        Self.inset + (time - visible.lowerBound) * scale
    }

    func time(_ x: CGFloat) -> Double {
        min(visible.upperBound, max(visible.lowerBound, visible.lowerBound + (x - Self.inset) / scale))
    }

    private func hitsHandle(_ mark: Double, at x: CGFloat) -> Bool {
        visible.contains(mark) && abs(x - self.x(mark)) <= Self.inset
    }

    func clickTime(at x: CGFloat, start: Double) -> Double {
        hitsHandle(start, at: x) ? start : time(x)
    }

    enum DragTarget: Equatable { case start(Double), end(Double), playhead }

    func dragTarget(from point: CGPoint, delta: CGFloat, start: Double, end: Double) -> DragTarget? {
        guard abs(delta) >= 3 else { return nil }
        // Only the visible handles on the lower track override scrubbing. Scrolling pans.
        if point.y < Self.rowHeight { return .playhead }
        let nearEnd = hitsHandle(end, at: point.x)
        if hitsHandle(start, at: point.x) && (!nearEnd || delta < 0) { return .start(start) }
        return nearEnd ? .end(end) : .playhead
    }

    enum Side { case left, right }
    func side(of time: Double) -> Side? {
        if time < visible.lowerBound { return .left }
        if time > visible.upperBound { return .right }
        return nil
    }

    // Steps in hundredths. Use whole clock boundaries rather than counting from
    // the left edge, so graduations stay on the same frames while panning.
    private static let steps = [1, 2, 5, 10, 20, 50, 100, 200, 500, 1000, 1500, 3000,
                                6000, 12000, 30000, 60000, 90000, 180000, 360000, 720000, 1080000]
    var step: Int {
        let minimum = (visible.upperBound - visible.lowerBound) * 100 / max(1, floor(usable / 50))
        var major = Self.steps.first(where: { Double($0) >= minimum - 0.000001 }) ?? 2160000
        while Double(major) < minimum - 0.000001 && major <= Int.max / 2 { major *= 2 }
        return major
    }

    struct Tick {
        let x: CGFloat
        let label: String?
    }

    var ticks: [Tick] {
        let major = step
        let minor = major % 5 == 0 ? major / 5 : max(1, major / 2)
        let first = (visible.lowerBound * 100 / Double(minor)).rounded(.up)
        let last = (visible.upperBound * 100 / Double(minor)).rounded(.down)
        guard let a = Int(exactly: first), let b = Int(exactly: last), a <= b,
              a >= 0, b <= Int.max / minor, b - a < 500 else { return [] }
        return (a...b).map { index in
            let units = index * minor
            let text = units % major == 0 ? Self.tickLabel(units, step: major) : nil
            return Tick(x: x(Double(units) / 100), label: text)
        }
    }

    private static func tickLabel(_ units: Int, step: Int) -> String {
        let clock = ClipSection.clock(Double(units / 100))
        if step >= 100 { return clock }
        if step >= 10 { return clock + ".\(units % 100 / 10)" }
        return clock + String(format: ".%02d", units % 100)
    }

    static func stamp(_ seconds: Double, hours: Bool) -> String {
        let value = ClipSection.hundredths(seconds)
        let prefix = hours || value >= 360000 ? String(format: "%02ld:", value / 360000) : ""
        return prefix + String(format: "%02ld:%02ld.%02ld", value / 6000 % 60, value / 100 % 60, value % 100)
    }

    /// Keep the current position fixed. Only the pointer's label yields when
    /// the two are close, including at the first and last pixel of the track.
    func labelFrame(at point: CGFloat, width w: CGFloat, avoiding other: CGRect? = nil) -> CGRect {
        let limit = max(0, width - w)
        var left = min(limit, max(0, point - w / 2))
        if let other, left < other.maxX + 5, left + w > other.minX - 5 {
            let before = other.minX - w - 5, after = other.maxX + 5
            left = before >= 0 && (point < other.midX || after > limit) ? before : after
        }
        return CGRect(x: min(limit, max(0, left)), y: 0, width: w, height: 18)
    }
}

/// A single drawing pass keeps the ruler lightweight during playback.
struct TimelineGraduations: View {
    let ruler: TimelineRuler
    let showsEnd: Bool
    let currentFrame: CGRect
    let hoverFrame: CGRect?

    var body: some View {
        Canvas { context, size in
            var lines = Path()
            var previous: CGFloat = -.infinity
            var limit = size.width
            func labelBox(_ label: String, at x: CGFloat) -> (GraphicsContext.ResolvedText, CGRect)? {
                let text = context.resolve(Text(verbatim: label).font(.system(size: 10).monospacedDigit())
                    .foregroundColor(.secondary))
                let box = ruler.labelFrame(at: x, width: text.measure(in: size).width)
                let safe = box.insetBy(dx: -4, dy: 0)
                guard !safe.intersects(currentFrame), hoverFrame?.intersects(safe) != true else { return nil }
                return (text, box)
            }

            // The final tick can fall short of the end for arbitrary movie lengths.
            if showsEnd, let (text, box) = labelBox(ClipSection.mark(ruler.visible.upperBound), at: size.width) {
                context.draw(text, at: CGPoint(x: box.midX, y: box.midY))
                limit = box.minX - 5
            }
            for tick in ruler.ticks {
                let x = tick.x.rounded() + 0.25
                lines.addRect(CGRect(x: x, y: tick.label == nil ? 24 : 21, width: 0.5,
                                     height: tick.label == nil ? 3 : 6))
                guard let label = tick.label, let (text, box) = labelBox(label, at: tick.x),
                      box.minX >= previous + 5, box.maxX <= limit else { continue }
                context.draw(text, at: CGPoint(x: box.midX, y: box.midY))
                previous = box.maxX
            }
            context.fill(lines, with: .color(.primary.opacity(0.42)))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
