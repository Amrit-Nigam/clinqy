import SwiftUI

struct WorkspaceSearchRequest: Identifiable {
    let id = UUID()
    let query: String
    let index: WorkspaceSearch.Index

    @MainActor init(query: String, model: WorkspaceModel) {
        self.query = query
        index = .init(chats: model.threads, saved: model.saved.entries,
                      schedules: Scheduler.all.sorted { $0.next < $1.next }.map {
                          .init(id: $0.id, title: $0.request, detail: $0.paused == true ? "Paused" : $0.next.formatted())
                      },
                      tasks: TaskStore.shared.records.sorted { $0.updatedAt > $1.updatedAt }.prefix(250).map {
                          .init(id: $0.id, title: $0.request, detail: "#\($0.shortID) · \($0.state.label)")
                      })
    }
}

struct WorkspaceSearchView: View {
    let index: WorkspaceSearch.Index
    let choose: (WorkspaceSearch.Target) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query: String
    @State private var scope = WorkspaceSearch.Scope.all
    @State private var matches = [WorkspaceSearch.Result]()
    @State private var selection = 0
    @State private var displayed: SearchKey?
    @State private var searchTask: Task<Void, Never>?
    @State private var pendingOpen: SearchKey?

    private struct SearchKey: Equatable {
        var query: String
        var scope: WorkspaceSearch.Scope
    }
    private var key: SearchKey { SearchKey(query: query, scope: scope) }

    init(index: WorkspaceSearch.Index, query: String, choose: @escaping (WorkspaceSearch.Target) -> Void) {
        self.index = index
        self.choose = choose
        _query = State(initialValue: query)
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                WorkspaceSearchField(text: $query, move: move, submit: openSelection, close: { dismiss() })
                    .frame(height: 30)
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Picker("Search in", selection: $scope) {
                ForEach(WorkspaceSearch.Scope.allCases, id: \.self) { choice in Text(choice.rawValue).tag(choice) }
            }.pickerStyle(.segmented).labelsHidden()
            Group {
                if displayed != key {
                    ProgressView().controlSize(.small)
                } else if matches.isEmpty {
                    ContentUnavailableView("No matches", systemImage: "magnifyingglass",
                                           description: Text("Try a shorter phrase or change the search area."))
                } else {
                    ScrollViewReader { reader in
                        ScrollView {
                            LazyVStack(spacing: 3) {
                                ForEach(Array(matches.enumerated()), id: \.element.id) { i, item in
                                    result(item, selected: selection == i).id(i)
                                }
                            }
                        }
                        .onChange(of: selection) { reader.scrollTo(selection) }
                        .onChange(of: displayed) { reader.scrollTo(0, anchor: .top) }
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                Label("Local search", systemImage: "lock")
                Spacer()
                if matches.count == 60 { Text("Top 60") }
                Text("↑ ↓  Choose     ↩  Open     Esc  Close")
            }.font(.caption).foregroundStyle(.secondary)
        }
        .frame(width: 508, height: 386).padding(16)
        .onChange(of: key, initial: true) { _, current in startSearch(current) }
        .onDisappear { searchTask?.cancel() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))) { _ in dismiss() }
    }

    private func startSearch(_ current: SearchKey) {
        searchTask?.cancel()
        if pendingOpen != current { pendingOpen = nil }
        searchTask = Task { @MainActor in
            if !current.query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(70)) } catch { return }
            }
            let snapshot = index
            let search = Task.detached(priority: .userInitiated) { snapshot.search(current.query, scope: current.scope) }
            let result = await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
            guard !Task.isCancelled, current == key else { return }
            selection = 0
            matches = result
            displayed = current
            if pendingOpen == current {
                pendingOpen = nil
                if let first = result.first { open(first.target) }
            }
        }
    }

    private func result(_ item: WorkspaceSearch.Result, selected: Bool) -> some View {
        Button {
            guard displayed == key else { return }
            open(item.target)
        } label: {
            HStack(spacing: 11) {
                Image(systemName: item.symbol).foregroundStyle(WorkspacePalette.tint).frame(width: 22)
                VStack(alignment: .leading, spacing: 3) {
                    highlighted(item.title).fontWeight(.medium).lineLimit(1)
                    highlighted(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Text(item.category).font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).frame(height: 48)
            .background(selected ? WorkspacePalette.tint.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func highlighted(_ value: String) -> Text {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = AttributedString(value)
        if !term.isEmpty, let range = value.localizedStandardRange(of: term),
           let match = Range(range, in: result) {
            result[match].underlineStyle = .single
            result[match].foregroundColor = WorkspacePalette.tint
        }
        return Text(result)
    }

    private func move(_ delta: Int) {
        guard displayed == key else { return }
        selection = CommandChoice.index(selection, moving: delta, count: matches.count)
    }

    private func openSelection() {
        guard displayed == key else { pendingOpen = key; return }
        guard matches.indices.contains(selection) else { return }
        open(matches[selection].target)
    }

    private func open(_ target: WorkspaceSearch.Target) {
        guard !Safety.screenLocked else { return }
        choose(target)
        dismiss()
    }
}

/// Handle the search field's navigation commands locally without a global keyboard monitor.
private struct WorkspaceSearchField: NSViewRepresentable {
    @Binding var text: String
    let move: (Int) -> Void
    let submit: () -> Void
    let close: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "Find chats, notes, tasks or shortcuts"
        field.setAccessibilityLabel("Search Clinqy")
        field.controlSize = .large
        field.font = .systemFont(ofSize: 15)
        field.stringValue = text
        field.delegate = context.coordinator
        field.maximumRecents = 0
        DispatchQueue.main.async { [weak field] in
            if let field, let window = field.window { window.makeFirstResponder(field) }
        }
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.currentEditor() == nil, field.stringValue != text { field.stringValue = text }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: WorkspaceSearchField
        init(_ parent: WorkspaceSearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch selector {
            case #selector(NSResponder.moveUp(_:)): parent.move(-1)
            case #selector(NSResponder.moveDown(_:)): parent.move(1)
            case #selector(NSResponder.insertNewline(_:)): parent.submit()
            case #selector(NSResponder.cancelOperation(_:)): parent.close()
            default: return false
            }
            return true
        }
    }
}
