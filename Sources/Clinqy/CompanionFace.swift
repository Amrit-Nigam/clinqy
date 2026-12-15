import AppKit
import SwiftUI

/// The mouth-free face used by both the menu-bar status item and the popover.
/// These animation states never imply task completion or cause task actions.
enum CompanionMood: String, CaseIterable {
    case idle, listen, think, busy, wait, sad, surprise, happy
    case laugh, wink, pause, sleep, peek, soft, grump, wake

    var label: String {
        switch self {
        case .idle: "Curious"
        case .listen: "Listening"
        case .think: "Thinking"
        case .busy: "Focused"
        case .wait: "Unsure"
        case .sad: "Concerned"
        case .surprise: "Surprised"
        case .happy: "Delighted"
        case .laugh: "Giggling"
        case .wink: "Wink"
        case .pause: "Paused"
        case .sleep: "Sleepy"
        case .peek: "Peekaboo"
        case .soft: "Content"
        case .grump: "Grumpy"
        case .wake: "Waking up"
        }
    }

    /// Choose the most readable frame when motion is disabled.
    var stillTime: Double {
        switch self {
        case .idle: 0
        case .listen: 0.43
        case .think: 0.6
        case .busy: 0.64
        case .wait: 0.74
        case .sad: 0.88
        case .surprise: 0.38
        case .happy: 0.6
        case .laugh: 0.47
        case .wink: 0.37
        case .pause: 0.53
        case .sleep: 2.1
        case .peek: 0.74
        case .soft: 0.92
        case .grump: 0.76
        case .wake: 0.53
        }
    }
}

// Logical 100 × 64 display units. Shared analytic curves from docs/product-review/index.html
// keep a low-rate status item and a high-rate popover on the same clock.
struct CompanionEye {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var tilt: Double
    var arc: Double

    private static func ease(_ x: Double) -> Double {
        let u = min(1, max(0, x))
        return u * u * (3 - 2 * u)
    }

    private static func beat(_ t: Double, _ on: Double, _ peak: Double, _ release: Double, _ off: Double) -> Double {
        ease((t - on) / (peak - on)) * (1 - ease((t - release) / (off - release)))
    }

    private static func blink(_ t: Double, _ on: Double, _ length: Double = 0.161) -> Double {
        beat(t, on, on + 0.36 * length, on + 0.47 * length, on + length)
    }

    private static func jump(_ t: Double, _ start: Double, _ end: Double) -> Double {
        let u = min(1, max(0, (t - start) / (end - start)))
        return 4 * u * (1 - u)
    }

    static func sample(_ mood: CompanionMood, at time: Double, right: Bool, still: Bool = false,
                       gaze: CGPoint? = nil, winkRight: Bool = true) -> Self {
        let t = still ? mood.stillTime : max(0, time)
        let dir = right ? 1.0 : -1.0
        let a = max(0, t - (right ? 0.018 : 0))
        let breathe = sin(t * 2.25) * 0.68 + sin(t * 1.07) * 0.32
        var h = 20.0, w = 13.5, d = 14.4, dx = 0.0, dy = 0.0
        var tilt = 0.0, arc = 0.0, close = 0.0
        let x = still ? 0.0 : Double(gaze?.x ?? 0)
        let y = still ? 0.0 : Double(gaze?.y ?? 0)
        let attention = still || gaze == nil ? 0.0 : 1.0
        let side = winkRight ? 1.0 : -1.0
        switch mood {
        case .peek:
            let down = beat(t, 0, 0.34, 0.51, 0.82) + 0.58 * beat(t, 0.78, 1.02, 1.25, 1.48)
            let tiptoe = beat(t, 0.44, 0.78, 1.29, 1.58)
            let peek = beat(a, 0.48, 0.72, 0.89, 1.1)
            let pop = jump(a, 1.34, 1.91)
            dx = -7.5 * tiptoe + 5.1 * pop
            dy = 17 * down + dir * 3.2 * peek - 6.8 * pop
            h = 17 - 12 * down + 6 * pop
            w = 14.6 + pop * 1.7
            close = (dir == 1 ? 0.93 : 0.06) * peek + blink(a, 1.22, 0.14)
            tilt = -0.13 * peek
        case .soft:
            let lean = beat(a, 0.08, 0.6, 1.42, 2.25)
            let flutter = beat(a, 0.24, 0.46, 1.29, 1.82)
            let sway = sin(5.35 * t) * lean
            h = 16 - 10.8 * flutter
            w = 15 + 4.95 * flutter
            arc = 6.85 * flutter
            dx = sway * 3.9
            dy = 1.3 + 4 * lean + dir * 2.5 * sway
            tilt = 0.12 * sway
            close = blink(a, 1.84)
        case .grump:
            let shake = beat(a, 0.32, 0.44, 0.81, 1.01) * sin(28 * t)
            let squint = beat(a, 0.08, 0.26, 1.15, 1.65)
            dx = 4 * shake - 6 * beat(t, 1, 1.14, 1.38, 1.69)
            dy = 2.75 * squint + dir * 0.82 * shake
            h = 14 - 4 * squint
            w = 16 + 1.45 * squint
            d = 14.5
            tilt = -dir * 0.47 * squint
            close = blink(a, 1.45, 0.18)
        case .wake:
            let left = dir == -1
            let opening = ease((a - (left ? 0.11 : 0.45)) / (left ? 0.42 : 0.36))
            let doze = beat(t, 0.69, 0.99, 1.03, 1.23)
            let stretch = jump(t, 1.03, 1.69)
            h = 4 + opening * 14 - 10.9 * doze + 10 * stretch
            arc = -4 * (1 - opening)
            w = 16 + 1.1 * stretch
            dx = -4 * beat(t, 0.19, 0.53, 0.75, 1.15)
            dy = 4.2 - 3.8 * opening - 5 * stretch + 2.6 * doze
            close = blink(a, 1.68, 0.155) + blink(a, 1.93, 0.15)
        case .idle:
            let u = t.truncatingRemainder(dividingBy: 13.65),
              v = a.truncatingRemainder(dividingBy: 13.65)
            let glance =
              beat(u, 1.06, 1.193, 1.79, 1.96)
                - 0.81 * beat(u, 2.17, 2.29, 2.69, 2.91)
                - 0.94 * beat(u, 6.18, 6.31, 7.85, 8.14)
                + 0.79 * beat(u, 10.18, 10.32, 11.48, 11.68)
            let peek = beat(v, 6.44, 6.69, 7.45, 7.9)
            let notice = beat(a, 0.05, 0.24, 0.42, 0.87)
            let reach = hypot(x, y) * 0.707
            dx = 9.5 * x + 6.6 * glance * (1 - attention)
            dy =
              6.3 * y
                + 0.74 * breathe
                - 1.45 * notice
                - dir * (x * 2.3 + peek * 2.8)
                - 2.6 * beat(u, 1.08, 1.21, 1.8, 2.1) * (1 - attention)
            h +=
              notice * 3
                + peek * (dir == 1 ? 3 : -3.4) * (1 - attention)
                + 0.48 * breathe
                + 2.6 * attention
                - 1.8 * reach
            w += attention * 0.85 - dir * x * 0.65
            d -= 1.35 * reach
            tilt = 0.09 * x
            close =
              blink(v, 0.73)
                + blink(v, 3.55, 0.175)
                + 0.92 * blink(v, 3.827, 0.148)
                + blink(v, 7.97)
                + blink(v, 12.27, 0.22)
        case .listen:
            let u = a.truncatingRemainder(dividingBy: 4.95)
            let lean = beat(u, 0, 0.23, 0.73, 1.5)
            let nod = beat(u, 0.72, 0.82, 0.85, 1.025) + 0.54 * beat(u, 1.06, 1.14, 1.17, 1.36)
            h = 23.6 + lean * 3.2 - 4.3 * nod + 0.84 * breathe
            w = 14.7 + 0.85 * lean + nod
            dx = x * 4.8 + 1.75 * lean
            dy = -1.5 - 2.1 * lean + 5.25 * nod + 0.6 * breathe - dir * (0.8 + 2.45 * lean)
            tilt = -0.12 * lean
            d = 15.5 + lean * 0.7
            close = blink(u, 1.92) + blink(u, 4.34, 0.2)
        case .think:
            let u = t.truncatingRemainder(dividingBy: 4.66),
              v = a.truncatingRemainder(dividingBy: 4.66)
            let right = beat(u, 0.08, 0.26, 0.94, 1.1),
              left = beat(u, 0.95, 1.08, 1.66, 1.87)
            let idea = beat(v, 1.76, 1.93, 2.11, 2.48)
            let up = beat(u, 0.06, 0.34, 1.7, 1.98)
            dx = 7.7 * right - 7 * left + 3.1 * beat(u, 3.18, 3.36, 3.96, 4.21)
            dy = -7 * up + dir * (right - left) * 1.92 - 2.45 * idea + 0.55 * breathe
            h = 17 - 2.25 * up - 3.8 * dir * (right - left) + 7.1 * idea
            w = 13.9 + idea * 1.25
            d = 14 + idea
            tilt = 0.11 * (right - left)
            close = blink(v, 1.62) + blink(v, 3.02, 0.21)
        case .busy:
            let u = t.truncatingRemainder(dividingBy: 2.38)
            func scan(_ start: Double, _ end: Double) -> Double { ease((u - start) / (end - start)) }
            dx =
              -5.8
                + 4.4 * scan(0.19, 0.31)
                + 3.9 * scan(0.51, 0.61)
                + 3.3 * scan(0.84, 0.95)
                - 11.6 * scan(1.04, 1.18)
                + 4.9 * scan(1.39, 1.51)
                + 6.7 * scan(1.81, 1.96)
                - 11.6 * scan(2.17, 2.31)
            dy = 3.65 * beat(u, 1.04, 1.24, 2.14, 2.36) - 1.4
            tilt = -dir * (0.235 + 0.055 * breathe)
            h = 11.4 + 0.6 * breathe - 1.2 * beat(u, 0.3, 0.53, 0.8, 0.99)
            w = 16.25
            d = 14.45
            close = blink(a.truncatingRemainder(dividingBy: 4.76), 2.131, 0.145)
        case .wait:
            let u = a.truncatingRemainder(dividingBy: 4.4)
            let cock = beat(u, 0.09, 0.33, 0.97, 1.4) + 0.5 * beat(u, 1.43, 1.62, 1.76, 2.21)
            dx = -3 - 2 * cock
            dy = -dir * (2.4 + 2.72 * cock) - 1.3 * cock + 0.52 * breathe
            w = 14.6 - dir * 0.8
            h = 16 + dir * (3.5 + 3.8 * cock)
            tilt = -0.135 * cock
            close = blink(u, 2.54)
        case .sad:
            let down = beat(a, 0.17, 0.68, 1.28, 1.75)
            let flinch = beat(a, 0.04, 0.14, 0.18, 0.34)
            h = 10.4 + 2.8 * flinch - 1.4 * down
            w = 16.5
            d = 13.9 - 0.82 * down
            tilt = dir * (0.38 + 0.115 * down)
            arc = 2.1
            dx = -3.25 * down
            dy = 2.2 + 5.3 * down - 4 * flinch + 0.75 * breathe
            close = blink(a.truncatingRemainder(dividingBy: 5.37), 1.44, 0.24)
        case .surprise:
            let u = a.truncatingRemainder(dividingBy: 4.92)
            let flinch = beat(u, 0.065, 0.199, 0.37, 0.74),
              again = beat(u, 0.83, 0.96, 1.03, 1.44)
            let settle = beat(u, 0.16, 0.36, 1.15, 1.83)
            h = 20 + 7 * flinch + 3.4 * again + 2 * settle
            w = 15 + 3.8 * flinch + 1.4 * again
            d = 14.4 + 2.4 * flinch
            dy = 2.1 - 7 * flinch - 3 * again - 2 * settle
            dx = 4 * again
            close = blink(u, 0.62, 0.136) + blink(u, 0.794, 0.122)
        case .happy:
            // Compress, take off, hit the floor and rebound. Lift the second eye just behind the first.
            let u = max(0, a - (dir == 1 ? 0.018 : 0))
            let wind = beat(u, 0, 0.09, 0.105, 0.193)
            let first = jump(u, 0.12, 0.54),
              second = jump(u, 0.59, 0.85)
            let land = beat(u, 0.474, 0.55, 0.579, 0.68) + 0.52 * beat(u, 0.795, 0.86, 0.889, 1)
            let smile = ease((u - 0.074) / 0.155)
            h = 15 - 9.5 * smile - 2.9 * wind + 1.45 * land
            w = 15 + 6.1 * smile + 1.5 * land
            dy = 3.3 * wind - 8.5 * first + 2.2 * land - 3.12 * second + 0.52 * breathe
            d = 15.5 + 1.1 * first
            arc = (8.4 + 1.45 * first - 2 * land) * smile
            tilt = -dir * 0.062
        case .laugh:
            let u = a.truncatingRemainder(dividingBy: 3.52)
            let ha = jump(u, 0.12, 0.4) + 0.77 * jump(u, 0.46, 0.71) + 0.51 * jump(u, 0.76, 1.03)
            let pinch = beat(u, 0.29, 0.41, 0.44, 0.52) + 0.75 * beat(u, 0.62, 0.72, 0.75, 0.82)
            h = 5.4 + 1.7 * pinch
            w = 19.2 + 2.1 * pinch
            dy = 1 - 6 * ha + 2.2 * pinch + dir * 1.97 * sin(13 * u) * beat(u, 0, 0.15, 0.92, 1.31)
            dx = 3.1 * sin(9 * t) * beat(u, 0, 0.19, 1, 1.34)
            arc = 7.4 + 1.4 * ha
            tilt = dir * (-0.19 + 0.07 * ha)
        case .wink:
            let u = a.truncatingRemainder(dividingBy: 4.5)
            let k = beat(u, 0.097, 0.19, 0.477, 0.654)
            let pop = beat(u, 0.595, 0.678, 0.705, 0.915)
            let tip = beat(u, 0.018, 0.206, 0.4, 0.8)
            let shut = dir == side
            h = 20 + (shut ? 3.24 * pop : 2.7 * k)
            w = 13.8 + (shut ? 1.6 * pop : 0.74 * k)
            dy = dir * side * tip * 2.42 - 1.75 * tip - 1.13 * pop
            dx = side * tip * 2.55
            arc = shut ? 3.3 * k : 0
            tilt = side * 0.135 * tip
            close = shut ? k : 0
        case .pause:
            let peek = beat(a.truncatingRemainder(dividingBy: 6.2), 1.12, 1.28, 1.43, 1.71) * (dir == 1 ? 1 : 0)
            h = 4.2 + 5.2 * peek
            w = 16.7
            dy = 2.65 - 2.6 * peek
        case .sleep:
            let droop = ease((a - 0.11) / 0.68),
              wake = beat(a, 0.72, 0.88, 0.96, 1.56)
            let shut = droop * (1 - 0.74 * wake)
            dy = 1 + 4.55 * shut + 0.99 * breathe + dir * 1.35 * wake
            arc = -4.05 * shut
            h = 14 - 9.9 * shut
            w = 14 + 3 * shut
        }
        if still && mood != .wink { close = 0 }
        let wide = w * (1 + 0.074 * close)
        return Self(x: 50 + d * dir + dx, y: 32 + dy + close * 1.25,
                    width: wide + (17.4 - wide) * close, height: h + (3.65 - h) * close,
                    tilt: tilt, arc: arc)
    }
}

extension CompanionEye {
    func blended(to target: Self, fraction: Double) -> Self {
        func mix(_ a: Double, _ b: Double) -> Double { a + (b - a) * fraction }
        return Self(x: mix(x, target.x), y: mix(y, target.y),
                    width: mix(width, target.width), height: mix(height, target.height),
                    tilt: mix(tilt, target.tilt), arc: mix(arc, target.arc))
    }

    fileprivate func paint(in c: CGContext, compact: Bool) {
        c.saveGState()
        defer { c.restoreGState() }
        c.translateBy(x: x, y: y)
        c.rotate(by: tilt)
        let w = width + (compact ? 1.4 : 0)
        let h = height + (compact ? 1.9 : 0)
        let arch = arc * Self.ease((w - h) / 6) * (compact ? 1.06 : 1)
        if abs(arch) > 0.01 {
            let reach = (w - h) * 0.5
            c.move(to: CGPoint(x: -reach, y: arch * 0.5))
            c.addQuadCurve(to: CGPoint(x: reach, y: arch * 0.5), control: CGPoint(x: 0, y: -arch * 1.5))
            c.setLineCap(.round)
            c.setLineWidth(h)
            c.replacePathWithStrokedPath()
        } else {
            let r = min(h, w) * (0.49 - 0.15 * Self.ease((h - 5) / 9))
            let upper = r * (1 - 0.88 * Self.ease((abs(tilt) - 0.14) / 0.27) * Self.ease((h - 4) / 4))
            let left = -w/2, right = w/2, top = -h/2, bottom = h/2
            c.move(to: CGPoint(x: 0, y: top))
            c.addArc(tangent1End: CGPoint(x: right, y: top), tangent2End: CGPoint(x: right, y: bottom), radius: upper)
            c.addArc(tangent1End: CGPoint(x: right, y: bottom), tangent2End: CGPoint(x: left, y: bottom), radius: r)
            c.addArc(tangent1End: CGPoint(x: left, y: bottom), tangent2End: CGPoint(x: left, y: top), radius: r)
            c.addArc(tangent1End: CGPoint(x: left, y: top), tangent2End: CGPoint(x: right, y: top), radius: upper)
            c.closePath()
        }
        if compact {
            c.setFillColor(CGColor(gray: 1, alpha: 1))
            c.fillPath()
        } else {
            let outline = c.path
            c.setShadow(offset: .zero, blur: max(1, 4.2 * abs(c.ctm.a)), color: CGColor(red: 0.2, green: 1, blue: 0.93, alpha: 0.56))
            c.setFillColor(CGColor(red: 0.55, green: 1, blue: 0.94, alpha: 1))
            c.fillPath()
            guard let outline, let glow = CompanionFrame.glow else { return }
            c.setShadow(offset: .zero, blur: 0, color: nil)
            c.addPath(outline)
            c.clip()
            c.drawLinearGradient(glow, start: CGPoint(x: 0, y: -h * 0.57), end: CGPoint(x: 0, y: h * 0.64),
                                 options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
    }
}

private struct CompanionFrame {
    let left, right: CompanionEye

    static let glow = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [
        CGColor(red: 0.89, green: 1, blue: 0.98, alpha: 1),
        CGColor(red: 0.62, green: 1, blue: 0.95, alpha: 1),
        CGColor(red: 0.16, green: 0.88, blue: 0.85, alpha: 1)
    ] as CFArray, locations: [0, 0.37, 1])

    init(mood: CompanionMood, time: Double, still: Bool, from previous: Self? = nil,
         gaze: CGPoint? = nil, winkRight: Bool = true) {
        let duration: Double = switch mood {
        case .happy, .laugh, .wink, .surprise: 0.135
        case .sad, .sleep: 0.34
        default: 0.215
        }
        func eye(right: Bool, previous: CompanionEye?) -> CompanionEye {
            let next = CompanionEye.sample(mood, at: time, right: right, still: still, gaze: gaze, winkRight: winkRight)
            guard !still, let previous else { return next }
            let u = min(1, max(0, (time - (right ? 0.016 : 0)) / duration))
            return previous.blended(to: next, fraction: u * u * (3 - 2 * u))
        }
        left = eye(right: false, previous: previous?.left)
        right = eye(right: true, previous: previous?.right)
    }

    func paint(in c: CGContext, size: CGSize) {
        let compact = size.width < 40
        c.saveGState()
        defer { c.restoreGState() }
        c.scaleBy(x: size.width / 100, y: size.height / 64)
        let bezel = CGPath(roundedRect: CGRect(x: 1, y: 1, width: 98, height: 62),
                           cornerWidth: 21, cornerHeight: 21, transform: nil)
        c.addPath(bezel)
        c.setFillColor(CGColor(red: 0.026, green: 0.049, blue: 0.081, alpha: 1))
        c.setStrokeColor(CGColor(gray: 0.86, alpha: compact ? 0.42 : 0.24))
        c.setLineWidth(compact ? 2 : 1)
        c.drawPath(using: .fillStroke)
        left.paint(in: c, compact: compact)
        right.paint(in: c, compact: compact)
    }
}

struct CompanionFace: View {
    let mood: CompanionMood
    let width: CGFloat
    let interactive: Bool

    init(mood: CompanionMood, width: CGFloat, interactive: Bool = false) {
        self.mood = mood
        self.width = width
        self.interactive = interactive
    }

    /// Draw in points so the status item also works when crossing displays at different scales.
    @MainActor static func image(mood: CompanionMood, time: Double, width: CGFloat) -> NSImage {
        let size = NSSize(width: width, height: (width * 0.64).rounded())
        let frame = CompanionFrame(mood: mood, time: time, still: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let image = NSImage(size: size, flipped: true) { rect in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            frame.paint(in: c, size: rect.size)
            return true
        }
        image.accessibilityDescription = "Clinqy · " + mood.label
        return image
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var started = Date()
    @State private var prior: CompanionFrame?
    @State private var reaction: CompanionMood?
    @State private var winkRight = true
    @State private var gaze: CGPoint?
    @State private var taps = 0
    @State private var tapped = Date.distantPast
    @State private var pressStarted: Date?
    @State private var crossed = 0
    @State private var zone = 0
    @State private var held = false
    @State private var returnTask: Task<Void, Never>?
    @State private var holdTask: Task<Void, Never>?

    private var current: CompanionMood { mood == .idle ? reaction ?? .idle : mood }

    private func frame(_ date: Date, mood: CompanionMood) -> CompanionFrame {
        CompanionFrame(mood: mood, time: date.timeIntervalSince(started), still: reduceMotion,
                       from: prior, gaze: gaze, winkRight: winkRight)
    }

    var body: some View {
        let face = TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion)) { clock in
            let pose = frame(clock.date, mood: current)
            let tilt = reduceMotion ? 0 : (pose.right.y - pose.left.y) * 0.85
            Canvas { context, size in
                context.withCGContext { pose.paint(in: $0, size: size) }
            }
            .rotationEffect(.degrees(tilt), anchor: .bottom)
        }
        .frame(width: width, height: width * 0.64)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Clinqy · " + current.label)
        .onChange(of: mood) { old, _ in
            let now = Date()
            prior = frame(now, mood: old == .idle ? reaction ?? .idle : old)
            started = now
            cancelGestures()
        }
        .onDisappear { cancelGestures() }

        if interactive && mood == .idle {
            face.contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let p):
                        gaze = CGPoint(x: 2 * p.x / width - 1, y: 2 * p.y / (width * 0.64) - 1)
                    case .ended: gaze = nil
                    }
                }
                .gesture(DragGesture(minimumDistance: 0).onChanged(drag).onEnded(release))
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Tap an eye to wink, hold to pet, or rub across both eyes.")
                .accessibilityAction { play(.wink) }
        } else {
            face
        }
    }

    private func play(_ next: CompanionMood, right: Bool = true) {
        returnTask?.cancel()
        let now = Date()
        prior = frame(now, mood: current)
        started = now
        winkRight = right
        reaction = next
        let delay = switch next {
        case .wink: 1450
        case .laugh: 1830
        case .soft: 2390
        default: 2120
        }
        returnTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            let now = Date()
            prior = frame(now, mood: next)
            started = now
            reaction = nil
        }
    }

    private func drag(_ event: DragGesture.Value) {
        if pressStarted == nil {
            pressStarted = event.time
            holdTask = Task { @MainActor in
                do { try await Task.sleep(for: .milliseconds(480)) } catch { return }
                held = true
                play(.soft)
            }
        }
        let x = event.location.x / width
        let direction = x < 0.39 ? -1 : x > 0.61 ? 1 : 0
        guard direction != 0 && direction != zone else { return }
        if zone != 0 {
            holdTask?.cancel()
            crossed += 1
            if crossed == 3 { play(.laugh) }
        }
        zone = direction
    }

    private func release(_ event: DragGesture.Value) {
        holdTask?.cancel()
        defer { pressStarted = nil; held = false; crossed = 0; zone = 0 }
        guard !held, crossed == 0 else { taps = 0; return }
        taps = event.time.timeIntervalSince(tapped) < 0.58 ? taps + 1 : 1
        tapped = event.time
        play(taps == 3 ? .grump : .wink, right: event.location.x >= width / 2)
        if taps == 3 { taps = 0 }
    }

    private func cancelGestures() {
        holdTask?.cancel()
        returnTask?.cancel()
        pressStarted = nil
        held = false
        crossed = 0
        taps = 0
        zone = 0
        reaction = nil
        gaze = nil
    }
}
