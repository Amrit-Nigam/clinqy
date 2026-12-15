import AppKit
import SwiftUI

@main
struct CompanionFaceTests {
    @MainActor static func main() {
        let moods = CompanionMood.allCases
        precondition(moods.count == 16)
        precondition(Set(moods.map(\.label)).count == moods.count)
        for mood in moods {
            for tick in 0..<1800 {
                let seconds = Double(tick) / 120
                let gaze = CGPoint(x: sin(seconds), y: cos(seconds))
                let left = CompanionEye.sample(mood, at: seconds, right: false, gaze: gaze)
                let right = CompanionEye.sample(mood, at: seconds, right: true, gaze: gaze)
                for eye in [left, right] {
                    precondition(eye.width >= 3 && eye.height >= 3 && eye.tilt.isFinite)
                    precondition(eye.x - eye.width / 2 >= 0 && eye.x + eye.width / 2 <= 100)
                    let half = (eye.height + abs(eye.arc)) / 2
                    precondition(eye.y - half >= 0 && eye.y + half <= 64)
                }
                precondition(left.x + left.width / 2 < right.x - right.width / 2)
            }
            for right in [false, true] {
                let before = CompanionEye.sample(mood, at: 0, right: right, still: true)
                let after = CompanionEye.sample(mood, at: 2, right: right, still: true, gaze: CGPoint(x: 1, y: 1))
                precondition(before.x == after.x && before.y == after.y && before.width == after.width)
                precondition(before.height == after.height && before.arc == after.arc && before.tilt == after.tilt)
            }
            let icon = CompanionFace.image(mood: mood, time: mood.stillTime, width: 29)
            precondition(icon.size == NSSize(width: 29, height: 19))
            precondition(!icon.isTemplate)
            precondition(icon.accessibilityDescription?.contains(mood.label) == true)
            guard let data = icon.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: data) else { fatalError("Unable to render \(mood)") }
            // Check that both lit eyes are legible over a dark bezel at menu-bar size.
            var bright = [0, 0]
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    if let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       pixel.alphaComponent > 0.95, pixel.greenComponent > 0.8 {
                        bright[x < bitmap.pixelsWide / 2 ? 0 : 1] += 1
                    }
                }
            }
            precondition(bright.min()! >= 3, "Unreadable eyes in \(mood)")
        }
        let blink = CompanionEye.sample(.idle, at: 0.798, right: false)
        precondition(blink.height < 4)
        for right in [false, true] {
            let closed = CompanionEye.sample(.wink, at: 0.3, right: right, winkRight: right)
            let open = CompanionEye.sample(.wink, at: 0.3, right: !right, winkRight: right)
            precondition(closed.height < 5 && open.height > 18)
        }
        let face = CompanionFace(mood: .idle, width: 100, interactive: true)
        let renderer = ImageRenderer(content: face)
        renderer.scale = 1
        guard let image = renderer.cgImage, image.width == 100, image.height == 64 else {
            fatalError("Unable to render the popover face")
        }
        let facePixels = NSBitmapImageRep(cgImage: image)
        for x in [36, 64] {
            guard let center = facePixels.colorAt(x: x, y: 32)?.usingColorSpace(.sRGB) else {
                fatalError("Missing eye")
            }
            precondition(center.greenComponent > 0.8 && center.blueComponent > 0.7)
        }
        print("PASS: 16 native face moods, 28,800 sampled poses, stills, wink direction, popover and menu-bar legibility")
        if CommandLine.arguments.count == 2 { writeSheet(moods, to: CommandLine.arguments[1]) }
    }

    @MainActor static func writeSheet(_ moods: [CompanionMood], to path: String) {
        let sheet = NSImage(size: NSSize(width: 640, height: 432))
        sheet.lockFocusFlipped(true)
        for (i, mood) in moods.enumerated() {
            let image = CompanionFace.image(mood: mood, time: mood.stillTime, width: 150)
            image.draw(in: NSRect(x: 5 + i % 4 * 160, y: 6 + i / 4 * 108, width: 150, height: 96),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        sheet.unlockFocus()
        let bitmap = NSBitmapImageRep(data: sheet.tiffRepresentation!)!
        let png = bitmap.representation(using: .png, properties: [:])!
        try! png.write(to: URL(fileURLWithPath: path))
    }
}
