import Foundation

@main struct GuideTests {
    static func main() throws {
        let first = GuideStep(instruction: "Choose Export", target: 2, checkpoint: "The format menu opens")
        let repair = GuideStep(instruction: "Open File, then look for Export", target: nil, checkpoint: "Export appears in the menu")
        let next = GuideStep(instruction: "Choose PDF", target: 1, checkpoint: "The export dialog appears")
        var walkthrough = GuideWalkthrough()

        precondition(walkthrough.isReviewing && walkthrough.current == nil && walkthrough.stepNumber == 1)
        walkthrough.show(first)
        precondition(!walkthrough.isReviewing && walkthrough.current == first && walkthrough.stepNumber == 1)

        walkthrough.beginReview(.stuck)
        precondition(walkthrough.isReviewing && walkthrough.current == first && walkthrough.completed.isEmpty)
        let stuckPrompt = try prompt(for: walkthrough, labels: [])
        let current = stuckPrompt["currentStep"] as? [String: String]
        precondition(current == ["instruction": first.instruction, "checkpoint": first.checkpoint, "userReport": "stuck"])
        precondition((stuckPrompt["currentControls"] as? [[String: Any]])?.isEmpty == true)
        precondition((stuckPrompt["earlierSteps"] as? [String])?.isEmpty == true)

        walkthrough.returnToStep()
        precondition(!walkthrough.isReviewing && walkthrough.current == first && walkthrough.followUp == nil)
        walkthrough.beginReview(.stuck)
        walkthrough.show(repair)
        precondition(walkthrough.current == repair && walkthrough.completed.isEmpty && walkthrough.stepNumber == 1)

        walkthrough.beginReview(.completed)
        let nextPrompt = try prompt(for: walkthrough, labels: ["Button · PDF"])
        precondition((nextPrompt["currentStep"] as? [String: String])?["userReport"] == "completed")
        let controls = nextPrompt["currentControls"] as? [[String: Any]]
        precondition(controls?.first?["index"] as? Int == 1 && controls?.first?["label"] as? String == "Button · PDF")
        precondition(walkthrough.current == repair && walkthrough.stepNumber == 1)
        walkthrough.show(next)
        precondition(walkthrough.completed == [repair] && walkthrough.current == next && walkthrough.stepNumber == 2)

        walkthrough.beginReview(.stuck)
        let laterPrompt = try prompt(for: walkthrough, labels: ["Button · Save"])
        precondition(laterPrompt["earlierSteps"] as? [String] == [repair.instruction])
        precondition((laterPrompt["currentStep"] as? [String: String])?["target"] == nil)

        let noLabels = #"{"instruction":"  Open the File menu  ","target":null,"checkpoint":"  The menu opens  "}"#
        precondition(GuideStep.parse(noLabels, count: 0) ==
                     GuideStep(instruction: "Open the File menu", target: nil, checkpoint: "The menu opens"))
        let invalid = #"{"instruction":"Choose Export","target":1,"checkpoint":"The menu opens"}"#
        precondition(GuideStep.parse(invalid, count: 0) == nil)
        print("Guide walkthrough and prompt checks passed")
    }

    private static func prompt(for walkthrough: GuideWalkthrough, labels: [String]) throws -> [String: Any] {
        let text = try GuideStep.prompt(goal: "Export a PDF", app: "Demo", previous: walkthrough.completed,
                                        labels: labels, current: walkthrough.current, followUp: walkthrough.followUp)
        guard let json = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            fatalError("Expected a JSON prompt")
        }
        return json
    }
}
