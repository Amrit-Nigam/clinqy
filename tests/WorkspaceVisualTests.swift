import Foundation

enum WorkspaceVisualTests {
    static func run(_ check: (Bool, String) -> Void) throws {
        let cube = WorkspaceVisual.cube
        let chart = WorkspaceVisual.sampleChart
        for example in [cube, chart, .sampleSteps] {
            let json = String(decoding: try JSONEncoder().encode(example), as: UTF8.self)
            let fenced = "\u{60}\u{60}\u{60}JSON \r\n\(json)\r\n\u{60}\u{60}\u{60}"
            let reopened = try WorkspaceVisual.parse(fenced)
            check(reopened == example, "Draw accepts CRLF fences and preserves example data")
        }

        check(chart.difference(from: 1, to: 2) == 30 && chart.difference(from: 2, to: 1) == -30,
              "Chart comparison uses the selected reference and preserves the sign")
        check(chart.difference(from: -1, to: 0) == nil, "A missing chart reference is safe")
        let allZero = WorkspaceVisual.Scale(lower: 0, upper: 0).bar(0)
        check(allZero.zero == 0 && allZero.end == 0, "An all-zero chart has a finite baseline")
        let negative = WorkspaceVisual.Scale(lower: -5, upper: 0).bar(-1)
        check(negative.zero == 1 && negative.end == 0.8, "An all-negative chart starts bars at the right edge")
        check(chart.valueLabel(1e-30) != chart.valueLabel(0), "Very small nonzero amounts remain readable")
        check(chart.valueLabel(999_999_999_999_999) != chart.valueLabel(1e15),
              "Large, distinct chart quantities keep distinct labels")
        let rates = try WorkspaceVisual.parse(#"{"kind":"chart","title":"Rates","answer":"The rate rose.","unit":"%","items":[{"label":"Before","detail":"3% in July.","value":3},{"label":"After","detail":"6% in August.","value":6}]}"#)
        check(rates.differenceLabel(3).hasSuffix(" percentage points"), "Use percentage points when comparing rates")

        var repeated = cube
        repeated.edges = [[1, 2], [2, 1], [2, 3], [Int.min, 2]]
        check(repeated.links.count == 2 && repeated.neighbors(of: 1) == [0, 2],
              "Linked point navigation ignores reversed duplicates and invalid endpoints")
        let front = WorkspaceProjection(items: cube.items, orbit: .front)
        let top = WorkspaceProjection(items: cube.items, orbit: .top)
        check(front.occluder(of: 4) == 0 && front.occluder(of: 0) == nil,
              "The front view identifies when one cube corner is behind another")
        check(top.occluder(of: 1) == 2, "The top view reports a different occluding corner")
        check(WorkspaceOrbit.front.turned(pitch: 100).pitch == .pi / 2, "Tilt stops at a useful overhead view")
        check(WorkspaceProjection(items: cube.items, yaw: .nan, pitch: 0).nodes.isEmpty, "Ignore invalid orbit angles")
        check(chart.spokenItem(at: 1)?.contains(chart.valueLabel(-5)) == true,
              "Reading a selected chart row includes its quantity")
        check(chart.spokenItem(at: 99) == nil, "Ignore an out-of-range narration selection")
    }
}
