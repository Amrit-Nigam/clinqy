import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct VisualInspection {
    var selection: Int
    var reference: Int?
    var orbit = WorkspaceOrbit.angled
    var showsLabels: Bool

    init(visual: WorkspaceVisual?, initial: Int = 0) {
        selection = visual?.items.indices.contains(initial) == true ? initial : 0
        showsLabels = visual.map { $0.kind == .model && $0.items.count <= 8 } ?? false
    }
}

private extension WorkspaceVisual.Kind {
    var title: String {
        switch self {
        case .chart: return "Comparison"
        case .steps: return "Walkthrough"
        case .model: return "3D schematic"
        }
    }

    var symbol: String {
        switch self {
        case .chart: return "chart.bar.xaxis"
        case .steps: return "list.number"
        case .model: return "cube"
        }
    }

    var part: String {
        switch self {
        case .chart: return "value"
        case .steps: return "step"
        case .model: return "point"
        }
    }
}

/// A drawing and its inspection state belong to one reply.
struct WorkspaceVisualView: View {
    let visual: WorkspaceVisual
    let compact: Bool
    @State private var inspection: VisualInspection
    @State private var expanded = false

    init(visual: WorkspaceVisual, compact: Bool = false) {
        self.visual = visual
        self.compact = compact
        _inspection = State(initialValue: VisualInspection(visual: visual))
    }

    var body: some View {
        if visual.valid {
            Group {
                if compact || (visual.kind != .model && visual.items.count > 6) {
                    preview
                } else {
                    VisualCard(visual: visual, inspection: $inspection, layout: .inline, expand: { expanded = true })
                }
            }
            .sheet(isPresented: $expanded) { VisualSheet(visual: visual, inspection: $inspection) }
        }
    }

    private var preview: some View {
        let kind = visual.kind
        let summary = previewSummary
        return Button { expanded = true } label: {
            HStack(spacing: 12) {
                thumbnail.accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(kind.title).font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: visual.title).font(.headline).lineLimit(2)
                    Text(verbatim: summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.callout.weight(.semibold)).foregroundStyle(WorkspacePalette.tint)
                    .padding(8)
            }
            .padding(10)
            .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .help("Open drawing")
        .accessibilityLabel(visual.title)
        .accessibilityValue("\(kind.title), \(summary)")
        .accessibilityHint("Open drawing")
    }

    private var previewSummary: String {
        let count = visual.items.count
        switch visual.kind {
        case .chart:
            let scale = visual.scale
            let lower = visual.valueLabel(scale.lower)
            if scale.lower == scale.upper { return "\(count) values at \(lower)" }
            return "\(count) values · \(lower) to \(visual.valueLabel(scale.upper))"
        case .steps:
            let first = visual.items.first?.label ?? ""
            return "\(count) steps · \(first)"
        case .model:
            let links = visual.links.count
            if links == 0 { return "\(count) points" }
            return "\(count) points · \(links) \(links == 1 ? "link" : "links")"
        }
    }

    @ViewBuilder private var thumbnail: some View {
        switch visual.kind {
        case .model:
            VisualModel(visual: visual, projection: WorkspaceProjection(items: visual.items, orbit: inspection.orbit),
                        selected: nil, showsLabels: false)
                .frame(width: 80, height: 70)
        case .chart:
            let scale = visual.scale
            VStack(spacing: 2) {
                ForEach(visual.items.indices, id: \.self) { index in
                    if let value = visual.items[index].value {
                        VisualBar(bar: scale.bar(value), negative: value < 0)
                            .frame(height: visual.items.count > 8 ? 2 : 5)
                    }
                }
            }
            .padding(.horizontal, 8)
            .frame(width: 80, height: 70)
            .background(WorkspacePalette.paper, in: RoundedRectangle(cornerRadius: 9))
        case .steps:
            Image(systemName: visual.kind.symbol)
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(WorkspacePalette.tint)
                .frame(width: 64, height: 70)
                .background(WorkspacePalette.paper, in: RoundedRectangle(cornerRadius: 9))
        }
    }
}

struct VisualSheet: View {
    let visual: WorkspaceVisual
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var speaker = ReplySpeaker.shared
    @State private var local: VisualInspection
    @State private var voiceID = UUID().uuidString
    @State private var narration: Narration?
    @State private var error: String?
    private let shared: Binding<VisualInspection>?

    private struct Narration: Equatable {
        let run: UUID
        let item: Int?
        let walkthrough: Bool
    }

    init(visual: WorkspaceVisual, initial: Int = 0) {
        self.visual = visual
        _local = State(initialValue: VisualInspection(visual: visual, initial: initial))
        shared = nil
    }

    init(visual: WorkspaceVisual, inspection: Binding<VisualInspection>) {
        self.visual = visual
        _local = State(initialValue: VisualInspection(visual: visual))
        shared = inspection
    }

    private var inspection: Binding<VisualInspection> { shared ?? $local }

    // Direct navigation cancels speech. Following the walkthrough updates the same selection silently.
    private var userInspection: Binding<VisualInspection> {
        Binding(get: { inspection.wrappedValue }, set: { next in
            if next.selection != inspection.wrappedValue.selection { stop() }
            inspection.wrappedValue = next
        })
    }

    var body: some View {
        let valid = visual.valid
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 10) {
                if valid {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(visual.kind.title, systemImage: visual.kind.symbol)
                            .font(.caption.weight(.medium)).foregroundStyle(WorkspacePalette.tint)
                        Text(verbatim: visual.title)
                            .font(.title2.weight(.semibold)).lineLimit(3).accessibilityAddTraits(.isHeader)
                    }
                }
                Spacer(minLength: 10)
                if speaker.source == voiceID {
                    Button(speaker.paused ? "Resume" : "Pause", action: speaker.togglePause)
                    Button("Stop", action: stop)
                } else if valid {
                    Button { begin(item: nil, walkthrough: true) } label: {
                        Label("Play walkthrough", systemImage: "speaker.wave.2")
                    }
                    .fixedSize()
                }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if valid {
                ScrollView {
                    Text(verbatim: visual.answer)
                        .textSelection(.enabled).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 90)
                VisualCard(visual: visual, inspection: userInspection, layout: .expanded, readSelection: {
                    begin(item: inspection.wrappedValue.selection, walkthrough: false)
                })
                .frame(maxHeight: .infinity)
            } else {
                Text("This drawing is unavailable.").foregroundStyle(.secondary)
                Spacer()
            }
            if let error {
                Label(error, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.secondary)
            } else if speaker.source == voiceID, let narration {
                narrationProgress(narration)
            }
        }
        .padding(20)
        .frame(width: 652, height: 590)
        .onDisappear(perform: stop)
        .onChange(of: speaker.source) { if speaker.source != voiceID { narration = nil } }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in stop() }
    }

    private func narrationProgress(_ current: Narration) -> some View {
        let part = visual.kind.part
        let label = current.item.map { "Reading \(part) \($0 + 1) of \(visual.items.count)" } ?? "Reading overview"
        return ProgressView(value: speaker.progress) { Text(speaker.paused ? "Paused · \(label)" : label) }
            .font(.caption)
    }

    private func stop() {
        narration = nil
        if speaker.source == voiceID { speaker.stop() }
    }

    private func begin(item: Int?, walkthrough: Bool) {
        guard visual.valid else { return }
        if speaker.source == voiceID { stop() }
        speak(Narration(run: UUID(), item: item, walkthrough: walkthrough))
    }

    private func speak(_ segment: Narration) {
        guard !Safety.screenLocked, !Safety.micInUse, !Voice.shared.busy, speaker.source == nil else {
            narration = nil
            error = "Stop other playback or recording before listening to the drawing."
            return
        }
        error = nil
        narration = segment
        let text: String
        if let item = segment.item {
            guard let spoken = visual.spokenItem(at: item) else { stop(); return }
            text = spoken
            inspection.selection.wrappedValue = item
        } else {
            text = visual.spokenOverview
        }
        if !speaker.play(text, source: voiceID, finished: {
            guard narration == segment else { return }
            let next = (segment.item ?? -1) + 1
            if segment.walkthrough, visual.items.indices.contains(next) {
                speak(Narration(run: segment.run, item: next, walkthrough: true))
            } else {
                narration = nil
            }
        }) {
            narration = nil
            error = "Couldn’t start playback. Check your voice settings."
        }
    }
}

struct VisualCard: View {
    enum Layout { case inline, example, expanded }

    let visual: WorkspaceVisual
    @Binding var inspection: VisualInspection
    let layout: Layout
    var expand: (() -> Void)? = nil
    var readSelection: (() -> Void)? = nil
    @GestureState private var drag = CGSize.zero
    @State private var exportIssue: String?
    @State private var copied = false

    private var selectedIndex: Int? {
        if visual.items.indices.contains(inspection.selection) { return inspection.selection }
        return visual.items.indices.first
    }

    var body: some View {
        if let index = selectedIndex {
            VStack(alignment: .leading, spacing: 12) {
                if layout != .expanded { header }
                if layout == .example {
                    Text(verbatim: visual.answer).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if layout != .inline {
                    HStack(alignment: .top, spacing: 14) {
                        drawing(index).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        Divider()
                        ScrollView {
                            inspector(index)
                                .padding(.trailing, 5)
                        }
                        .frame(width: 215)
                    }
                } else {
                    drawing(index)
                    Divider()
                    inspector(index)
                }
                if let exportIssue {
                    Label(exportIssue, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary).font(.callout)
                }
            }
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 14))
            .task(id: copied) {
                guard copied else { return }
                do {
                    try await Task.sleep(for: .seconds(2))
                    copied = false
                }
                catch { return }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 9) {
            VStack(alignment: .leading, spacing: 4) {
                Label(visual.kind.title, systemImage: visual.kind.symbol)
                    .font(.caption.weight(.medium)).foregroundStyle(WorkspacePalette.tint)
                Text(verbatim: visual.title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 0)
            shareMenu
            if let expand {
                WorkspaceIconButton(symbol: "arrow.up.left.and.arrow.down.right", label: "Expand drawing", action: expand)
            }
        }
    }

    private var shareMenu: some View {
        Menu {
            Button("Save image…") { export(copy: false) }
            Button("Copy image") { export(copy: true) }
            Button("Copy outline") {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(visual.summary, forType: .string)
                exportIssue = copied ? nil : "Couldn’t copy the outline."
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "square.and.arrow.up")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help(copied ? "Copied" : "Save or copy drawing")
        .accessibilityLabel(copied ? "Copied" : "Save or copy drawing")
    }

    private func inspector(_ index: Int) -> some View {
        let item = visual.items[index]
        let part = visual.kind.part
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text("\(index + 1) of \(visual.items.count)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityLabel("\(part.capitalized) \(index + 1) of \(visual.items.count)")
                Spacer()
                WorkspaceIconButton(symbol: "chevron.left", label: "Previous \(part)") { move(-1, from: index) }
                    .disabled(index == 0)
                WorkspaceIconButton(symbol: "chevron.right", label: "Next \(part)") { move(1, from: index) }
                    .disabled(index == visual.items.count - 1)
                if layout == .expanded { shareMenu }
            }
            Text(verbatim: item.label).font(.headline).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            if let value = item.value {
                Text(visual.valueLabel(value)).font(.title3.weight(.semibold).monospacedDigit())
                    .textSelection(.enabled)
            }
            if let readSelection {
                Button(action: readSelection) { Label("Read selected \(part)", systemImage: "speaker.wave.2") }
                    .controlSize(.small)
            }
            Text(verbatim: item.detail).lineSpacing(2).textSelection(.enabled)
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            switch visual.kind {
            case .chart: chartReference(index)
            case .model: modelInspector(index)
            case .steps: EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func move(_ step: Int, from index: Int) {
        let next = index + step
        if visual.items.indices.contains(next) { inspection.selection = next }
    }

    @ViewBuilder private func chartReference(_ index: Int) -> some View {
        if let reference = inspection.reference,
           let difference = visual.difference(from: reference, to: index),
           let base = visual.items[reference].value {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top, spacing: 5) {
                    Label("Reference", systemImage: "pin.fill").font(.caption.weight(.semibold))
                    Spacer()
                    Button { inspection.reference = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).help("Clear reference").accessibilityLabel("Clear reference")
                }
                Text(verbatim: visual.items[reference].label + " · " + visual.valueLabel(base))
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                if reference != index {
                    Label(visual.differenceLabel(difference), systemImage: "plus.forwardslash.minus")
                        .font(.callout.weight(.semibold)).foregroundStyle(WorkspacePalette.tint)
                        .accessibilityLabel("Difference from reference")
                        .accessibilityValue(visual.differenceLabel(difference))
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(WorkspacePalette.paper, in: RoundedRectangle(cornerRadius: 8))
        }
        if inspection.reference != index {
            Button { inspection.reference = index } label: {
                Label("Set as reference", systemImage: "pin")
            }
            .controlSize(.small)
            .help("Compare other values with the selected value")
        }
    }

    private func modelInspector(_ index: Int) -> some View {
        let neighbors = visual.neighbors(of: index)
        let behind = projection.occluder(of: index)
        return VStack(alignment: .leading, spacing: 7) {
            Picker("Point", selection: $inspection.selection) {
                ForEach(visual.items.indices, id: \.self) { point in
                    Text("\(point + 1). \(visual.items[point].label)").tag(point)
                }
            }
            .pickerStyle(.menu).controlSize(.small)
            if !neighbors.isEmpty {
                Menu {
                    ForEach(neighbors, id: \.self) { point in
                        Button("\(point + 1). \(visual.items[point].label)") { inspection.selection = point }
                    }
                } label: {
                    Label(neighbors.count == 1 ? "1 linked point" : "\(neighbors.count) linked points",
                          systemImage: "arrow.triangle.branch")
                }
                .controlSize(.small)
                .help("Jump to a point connected to this one")
            }
            if let behind {
                Text("Behind \(visual.items[behind].label) in this view.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var projection: WorkspaceProjection {
        let orbit = inspection.orbit.turned(yaw: drag.width * 0.012, pitch: drag.height * 0.012)
        return WorkspaceProjection(items: visual.items, orbit: orbit)
    }

    @ViewBuilder private func drawing(_ index: Int) -> some View {
        switch visual.kind {
        case .model:
            modelDrawing(index)
        case .chart, .steps:
            VStack(alignment: .leading, spacing: 8) {
                if visual.kind == .chart { VisualChartScale(visual: visual, scale: visual.scale) }
                if layout != .inline {
                    ScrollViewReader { scroll in
                        ScrollView { rows(index) }
                            .onChange(of: index, initial: true) { scroll.scrollTo(index, anchor: .center) }
                    }
                } else {
                    rows(index)
                }
            }
        }
    }

    private func rows(_ index: Int) -> some View {
        VisualRows(visual: visual, selected: index, reference: inspection.reference, choose: {
            inspection.selection = $0
        })
    }

    private func modelDrawing(_ index: Int) -> some View {
        let current = projection
        return VStack(alignment: .leading, spacing: 8) {
            GeometryReader { box in
                VisualModel(visual: visual, projection: current, selected: index, showsLabels: inspection.showsLabels)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 4).updating($drag) { value, state, _ in
                        state = value.translation
                    }.onEnded { value in
                        inspection.orbit = inspection.orbit.turned(yaw: value.translation.width * 0.012,
                                                                  pitch: value.translation.height * 0.012)
                    }.exclusively(before: SpatialTapGesture().onEnded { value in
                        if let point = VisualModel.hit(value.location, in: box.size, projection: current) {
                            inspection.selection = point
                        }
                    }))
                    .accessibilityHidden(true)
            }
            .frame(height: layout == .expanded ? 244 : 204)
            modelControls
        }
    }

    private var modelControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Menu("View") {
                    Button("Angled view") { inspection.orbit = .angled }
                    Button("Front view") { inspection.orbit = .front }
                    Button("Right view") { inspection.orbit = .right }
                    Button("Top view") { inspection.orbit = .top }
                    Divider()
                    Toggle("Show point numbers", isOn: $inspection.showsLabels)
                }
                .fixedSize().controlSize(.small).accessibilityLabel("Schematic view")
                Spacer(minLength: 0)
                orbitButton("arrow.left", "Rotate left", yaw: -.pi / 8)
                orbitButton("arrow.right", "Rotate right", yaw: .pi / 8)
                orbitButton("arrow.up", "Tilt up", pitch: .pi / 8)
                orbitButton("arrow.down", "Tilt down", pitch: -.pi / 8)
            }
            Text("Drag to rotate. Select a point to inspect it.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func orbitButton(_ symbol: String, _ label: String, yaw: Double = 0, pitch: Double = 0) -> some View {
        WorkspaceIconButton(symbol: symbol, label: label) {
            inspection.orbit = inspection.orbit.turned(yaw: yaw, pitch: pitch)
        }
    }

    @MainActor private func export(copy: Bool) {
        exportIssue = nil
        guard let index = selectedIndex else { return }
        let render = ImageRenderer(content:
            VStack(alignment: .leading, spacing: 16) {
                Text(verbatim: visual.title).font(.title.bold())
                Text(verbatim: visual.answer).lineSpacing(3)
                switch visual.kind {
                case .model:
                    VisualModel(visual: visual, projection: projection, selected: index, showsLabels: inspection.showsLabels)
                        .frame(height: 380)
                    Text(verbatim: visual.items[index].label).font(.headline)
                    Text(verbatim: visual.items[index].detail)
                case .chart, .steps:
                    if visual.kind == .chart {
                        VisualChartScale(visual: visual, scale: visual.scale)
                    }
                    VisualRows(visual: visual, selected: index, reference: inspection.reference, choose: nil)
                    if let reference = inspection.reference, let difference = visual.difference(from: reference, to: index) {
                        Text("\(visual.items[index].label) compared with \(visual.items[reference].label) · \(visual.differenceLabel(difference))")
                            .font(.callout)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(30).frame(width: 720, alignment: .leading).background(Color.white)
            .foregroundStyle(Color.black).environment(\.colorScheme, .light))
        render.scale = 2
        guard let image = render.cgImage, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            exportIssue = "Couldn’t render the drawing."
            return
        }
        if copy {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setData(png, forType: .png)
            if !copied { exportIssue = "Couldn’t copy the drawing." }
            return
        }
        let dialog = NSSavePanel()
        dialog.allowedContentTypes = [.png]
        dialog.nameFieldStringValue = "Clinqy drawing.png"
        guard dialog.runModal() == .OK, let file = dialog.url else { return }
        do { try png.write(to: file, options: .atomic) }
        catch { exportIssue = "Couldn’t save the drawing. Choose another folder." }
    }
}

private struct VisualChartScale: View {
    let visual: WorkspaceVisual
    let scale: WorkspaceVisual.Scale

    var body: some View {
        let lower = visual.valueLabel(scale.lower)
        let upper = visual.valueLabel(scale.upper)
        if scale.lower == scale.upper {
            Text("All values are \(lower)").font(.caption).foregroundStyle(.secondary)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text(lower).fixedSize()
                    Spacer(minLength: 0)
                    if scale.lower < 0, scale.upper > 0 {
                        Text("Bars start at zero").fixedSize()
                        Spacer(minLength: 0)
                    }
                    Text(upper).fixedSize()
                }
                Text("Scale from \(lower) to \(upper)")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .environment(\.layoutDirection, .leftToRight)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Scale from \(lower) to \(upper). Bars start at zero.")
        }
    }
}

private struct VisualRows: View {
    let visual: WorkspaceVisual
    let selected: Int
    let reference: Int?
    let choose: ((Int) -> Void)?

    var body: some View {
        let scale = visual.scale
        let marker = reference.flatMap { visual.items.indices.contains($0) ? visual.items[$0].value : nil }
            .map { scale.position($0) }
        return VStack(alignment: .leading, spacing: 5) {
            ForEach(visual.items.indices, id: \.self) { index in
                let item = visual.items[index]
                if let choose {
                    Button { choose(index) } label: { row(item, index: index, scale: scale, marker: marker) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(index + 1). \(item.label)")
                        .accessibilityValue(accessibilityValue(item, index: index))
                        .accessibilityAddTraits(selected == index ? .isSelected : []).id(index)
                } else {
                    row(item, index: index, scale: scale, marker: marker)
                    if visual.kind == .steps {
                        Text(verbatim: item.detail).foregroundStyle(.secondary).padding(.leading, 38)
                    }
                }
            }
        }
    }

    private func accessibilityValue(_ item: WorkspaceVisual.Item, index: Int) -> String {
        var parts: [String] = []
        if let value = item.value { parts.append(visual.valueLabel(value)) }
        if index == reference { parts.append("Reference") }
        return parts.joined(separator: ", ")
    }

    private func row(_ item: WorkspaceVisual.Item, index: Int, scale: WorkspaceVisual.Scale, marker: Double?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let value = item.value {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 7) {
                        rowLabel(item, index: index).fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 0)
                        amount(value).fixedSize(horizontal: true, vertical: true)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        rowLabel(item, index: index)
                        amount(value)
                    }
                }
                VisualBar(bar: scale.bar(value), negative: value < 0, reference: marker)
                    .frame(height: 11).accessibilityHidden(true)
            } else {
                rowLabel(item, index: index)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(index == selected ? WorkspacePalette.tint.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(index == selected ? WorkspacePalette.tint.opacity(0.56) : .clear))
        .contentShape(Rectangle())
    }

    private func rowLabel(_ item: WorkspaceVisual.Item, index: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            if visual.kind == .steps {
                Text("\(index + 1)").font(.caption.bold()).frame(width: 22, height: 22)
                    .foregroundStyle(selected == index ? Color.white : WorkspacePalette.tint)
                    .background(selected == index ? WorkspacePalette.button : WorkspacePalette.tint.opacity(0.12), in: Circle())
            }
            Text(verbatim: item.label).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            if index == reference {
                Image(systemName: "pin.fill").font(.caption).foregroundStyle(WorkspacePalette.tint)
            }
        }
    }

    private func amount(_ number: Double) -> some View {
        Text(visual.valueLabel(number)).font(.callout.monospacedDigit()).fixedSize(horizontal: false, vertical: true)
    }
}

private struct VisualBar: View {
    let bar: WorkspaceVisual.Bar
    let negative: Bool
    var reference: Double?

    var body: some View {
        GeometryReader { box in
            let width = box.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.09))
                Capsule().fill(negative ? Color.orange : WorkspacePalette.tint)
                    .frame(width: width * abs(bar.end - bar.zero))
                    .offset(x: width * min(bar.zero, bar.end))
                Rectangle().fill(Color.primary.opacity(0.65)).frame(width: 1)
                    .offset(x: max(0, width - 1) * bar.zero)
                if let reference {
                    Path { path in
                        let x = 1 + max(0, width - 2) * reference
                        path.move(to: CGPoint(x: x, y: -1))
                        path.addLine(to: CGPoint(x: x, y: box.size.height + 1))
                    }
                    .stroke(Color.primary, style: StrokeStyle(lineWidth: 2, dash: [2, 2]))
                }
            }
        }
        .environment(\.layoutDirection, .leftToRight)
    }
}

private struct VisualModel: View {
    let visual: WorkspaceVisual
    let projection: WorkspaceProjection
    let selected: Int?
    let showsLabels: Bool

    private static func radius(_ node: WorkspaceProjection.Node, size: CGSize) -> CGFloat {
        max(4, node.radius * min(size.width, size.height) * 0.43)
    }

    private static func point(_ node: WorkspaceProjection.Node, size: CGSize) -> CGPoint {
        let scale = min(size.width, size.height) * 0.43
        return CGPoint(x: size.width / 2 + node.x * scale, y: size.height / 2 + node.y * scale)
    }

    static func hit(_ location: CGPoint, in size: CGSize, projection: WorkspaceProjection) -> Int? {
        let targets = projection.nodes.compactMap { node -> (node: WorkspaceProjection.Node, distance: CGFloat, visible: Bool)? in
            let center = point(node, size: size)
            let distance = hypot(location.x - center.x, location.y - center.y)
            let radius = radius(node, size: size)
            guard distance <= max(13, radius) else { return nil }
            return (node, distance, distance <= radius)
        }
        return targets.min { a, b in
            if a.visible != b.visible { return a.visible }
            if !a.visible, a.distance != b.distance { return a.distance < b.distance }
            let near = a.node.drawDepth
            let far = b.node.drawDepth
            return near == far ? a.node.index > b.node.index : near > far
        }?.node.index
    }

    /// Depth-sort short link segments together with the projected spheres.
    private struct Layer {
        let depth: Double
        let node: WorkspaceProjection.Node?
        var start: CGPoint = .zero
        var end: CGPoint = .zero
        var accent = false
    }

    private func layers(_ size: CGSize) -> [Layer] {
        let nodes = projection.nodes
        var layers = nodes.map { Layer(depth: $0.drawDepth, node: $0) }
        for link in visual.links {
            guard nodes.indices.contains(link.first), nodes.indices.contains(link.second) else { continue }
            let first = nodes[link.first], last = nodes[link.second]
            let from = Self.point(first, size: size), to = Self.point(last, size: size)
            func at(_ t: Double) -> CGPoint {
                CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
            }
            for segment in 0..<20 {
                let t = Double(segment) / 20
                let depth = first.depth + (last.depth - first.depth) * (t + 0.025)
                layers.append(Layer(depth: depth, node: nil, start: at(t), end: at(t + 0.05),
                                    accent: selected == link.first || selected == link.second))
            }
        }
        return layers.sorted { $0.depth < $1.depth }
    }

    var body: some View {
        Canvas { context, size in
            for layer in layers(size) {
                if let node = layer.node {
                    draw(node, in: context, size: size)
                } else {
                    var path = Path()
                    path.move(to: layer.start)
                    path.addLine(to: layer.end)
                    let shade = layer.accent ? Color(red: 0.56, green: 0.84, blue: 1) : Color(red: 0.57, green: 0.64, blue: 0.76)
                    context.stroke(path, with: .color(shade), style: StrokeStyle(lineWidth: layer.accent ? 3.4 : 2.2, lineCap: .round))
                }
            }
            if let selected, let node = projection.nodes.first(where: { $0.index == selected }) {
                mark(node, in: context, size: size, selected: true)
            }
        }
        .background(RadialGradient(colors: [Color(red: 0.13, green: 0.18, blue: 0.28), Color(red: 0.055, green: 0.075, blue: 0.12)],
                                   center: .center, startRadius: 0, endRadius: 260))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func draw(_ node: WorkspaceProjection.Node, in context: GraphicsContext, size: CGSize) {
        let center = Self.point(node, size: size)
        let radius = Self.radius(node, size: size)
        let rect = CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
        let sphere = Path(ellipseIn: rect)
        let hue = Double([0.58, 0.46, 0.71, 0.09, 0.93, 0.53][node.index % 6])
        let middle = Color(hue: hue, saturation: 0.69, brightness: 1)
        let edge = Color(hue: hue, saturation: 0.88, brightness: 0.42)
        context.fill(sphere, with: .radialGradient(Gradient(colors: [.white, middle, edge]),
                     center: CGPoint(x: center.x - radius * 0.34, y: center.y - radius * 0.4), startRadius: 0, endRadius: radius * 1.38))
        if showsLabels, node.index != selected { mark(node, in: context, size: size, selected: false) }
    }

    private func mark(_ node: WorkspaceProjection.Node, in context: GraphicsContext, size: CGSize, selected: Bool) {
        let center = Self.point(node, size: size)
        let radius = Self.radius(node, size: size)
        if selected {
            let ring = CGRect(x: center.x - radius - 4, y: center.y - radius - 4,
                              width: 2 * radius + 8, height: 2 * radius + 8)
            let style = StrokeStyle(lineWidth: 1.5, dash: projection.occluder(of: node.index) == nil ? [] : [3, 2])
            context.stroke(Path(ellipseIn: ring), with: .color(.white), style: style)
        }
        if showsLabels {
            let point = CGPoint(x: min(size.width - 12, max(12, center.x)),
                                y: max(12, center.y - radius - 12))
            let badge = CGRect(x: point.x - 10, y: point.y - 8, width: 20, height: 16)
            let dark = Color(red: 0.055, green: 0.075, blue: 0.12)
            context.fill(Path(roundedRect: badge, cornerRadius: 4), with: .color(selected ? .white : dark))
            context.draw(Text("\(node.index + 1)").font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(selected ? dark : .white), at: point)
        }
    }
}
