import SwiftUI

/// Keep the two versions readable as independent sentences. Mark changed text
/// visually and expose its status through the labeled original and edited columns.
struct WorkspaceDiffView: View {
    private let comparison: WorkspaceDiff
    @State private var showSpaces = false

    init(original: String, edited: String) {
        comparison = WorkspaceDiff(original: original, edited: edited)
    }

    private func render(_ version: WorkspaceDiff.Segment.Kind) -> AttributedString {
        var text = AttributedString()
        for segment in comparison.segments where segment.kind == .same || segment.kind == version {
            var fragment = segment.text
            if showSpaces, segment.kind != .same {
                fragment = fragment.replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
                    .replacingOccurrences(of: " ", with: "·")
                    .replacingOccurrences(of: "\t", with: "⇥")
                    .replacingOccurrences(of: "\n", with: "↵\n")
            }
            var value = AttributedString(fragment)
            switch segment.kind {
            case .same: break
            case .added:
                value.underlineStyle = .single
                value.backgroundColor = Color.green.opacity(0.21)
            case .removed:
                value.strikethroughStyle = .single
                value.backgroundColor = Color.red.opacity(0.18)
            }
            text.append(value)
        }
        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if !comparison.changed {
                Text("No changes from the original").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 10) {
                    Label("Original", systemImage: "minus.circle").foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Label("Edited copy", systemImage: "plus.circle").foregroundStyle(.green)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.font(.callout.weight(.medium))
                ScrollView {
                    HStack(alignment: .top, spacing: 12) {
                        column(.removed, label: "Original")
                        Divider()
                        column(.added, label: "Edited copy")
                    }.frame(maxWidth: .infinity)
                }
                Divider()
                HStack {
                    Text(comparison.isCoarse ? "Block comparison" : "Changes against the original")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Toggle("Show spacing", isOn: $showSpaces).toggleStyle(.checkbox)
                        .help("Mark changed spaces, tabs and line breaks")
                }.font(.caption)
            }
        }
        .padding(12)
        .background(WorkspacePalette.paper, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WorkspacePalette.line))
    }

    private func column(_ kind: WorkspaceDiff.Segment.Kind, label: String) -> some View {
        let display = render(kind)
        return Text(display)
            .font(.system(size: 14)).lineSpacing(4).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(Text(verbatim: label + ". " + String(display.characters)))
    }
}
