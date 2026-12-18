import Foundation

@main struct StatsTests {
    static func main() {
        let first = "00000000-0000-4000-8000-000000000001"
        let second = "00000000-0000-4000-8000-000000000002"
        let runs = Stats.parse("""
        === Legacy request
        [  0.10s] ✓ Legacy result
        === First browser request [run:\(first)]
        === Second browser request [run:\(second)]
        [  0.50s] turn 0 · 400 ms [run:\(first)]
        [  0.60s]     ✗ no matching field [run:\(second)]
        [  0.80s] ✓ First result [run:\(first)]
        [  1.00s] ✗ Second result [run:\(second)]
        """)
        precondition(runs.count == 3 && runs[0].id == nil && runs[0].answer == "Legacy result")
        precondition(runs[1].id == first && runs[1].turns.count == 1 && runs[1].ok == true)
        precondition(runs[1].stepFailures.isEmpty && runs[1].answer == "First result")
        precondition(runs[2].id == second && runs[2].turns.isEmpty && runs[2].ok == false)
        precondition(runs[2].stepFailures == ["no matching field"])
        print("PASS legacy logs and interleaved run correlation")
    }
}
