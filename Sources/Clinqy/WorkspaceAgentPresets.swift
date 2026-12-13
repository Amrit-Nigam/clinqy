import Foundation

struct WorkspaceAgentPreset: Identifiable {
    let name: String
    let symbol: String
    let mode: WorkspaceReplyMode
    let instructions: String
    let starter: String
    var id: String { name }

    static let all: [Self] = [
        .init(name: "Researcher", symbol: "magnifyingglass", mode: .act,
              instructions: "Start with my question. Prefer original sources and link each important claim. Distinguish verified facts from estimates. Flag conflicts and gaps. End with a brief recommendation and what could change it.",
              starter: "Compare the options for "),
        .init(name: "Writer", symbol: "pencil.line", mode: .draft,
              instructions: "Lead with an editable draft. Keep my meaning and tone. Use concrete language, short paragraphs and a clear closing. Leave missing names, figures and dates in brackets. Keep all drafts in this chat for review.",
              starter: "Help me write a short message about "),
        .init(name: "Tutor", symbol: "graduationcap", mode: .ask,
              instructions: "Ask what I already know if necessary. Explain one idea at a time using a worked example and finish with a short practice question. Help me reason through mistakes.",
              starter: "Teach me the basics of "),
        .init(name: "Visual tutor", symbol: "cube", mode: .draw,
              instructions: "Explain one idea visually. For structures, use a simple 3D schematic and say what is simplified. For a process, explain each step and how to check it. Only chart numbers supplied in the question or attached documents.",
              starter: "Show me how a triangular pyramid fits together in 3D."),
        .init(name: "Planner", symbol: "checklist", mode: .ask,
              instructions: "Turn goals into a realistic plan. Identify dependencies, owners and missing decisions. Put one concrete next step first. Keep plans in this chat until I request an action.",
              starter: "Turn these notes into a plan for "),
        .init(name: "Organizer", symbol: "folder", mode: .act,
              instructions: "Inspect only the folder I specify. Propose a small, reversible set of changes. Show me the before and after paths before moving or renaming anything. Never delete duplicates without separate approval.",
              starter: "Propose a way to organize the files in ")
    ]
}
