import AppKit
import SwiftUI

final class VocabularyWindow: NSWindow {
    init(vocabulary: Vocabulary, edit: @escaping (String?) -> Void, remove: @escaping (String) -> Void) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 770, height: 570),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable],
                   backing: .buffered, defer: false)
        title = "Personal Vocabulary"
        isReleasedWhenClosed = false
        contentMinSize = NSSize(width: 710, height: 420)
        contentView = NSHostingView(rootView: VocabularyView(vocabulary: vocabulary, edit: edit, remove: remove))
        center()
        setFrameAutosaveName("TinyDictateVocabulary")
    }
}

private final class VocabularyFilters: ObservableObject {
    @Published var query = ""
    @Published var scope = "All terms"
    @Published var frequentFirst = false
}

private struct VocabularyView: View {
    @ObservedObject var vocabulary: Vocabulary
    let edit: (String?) -> Void
    let remove: (String) -> Void
    @ObservedObject private var filters = VocabularyFilters()

    var body: some View {
        let rows = vocabulary.rows
        let visible = rows.filter { row in
            (filters.scope == "All terms" || row.source == filters.scope) &&
                (filters.query.isEmpty || row.term.localizedCaseInsensitiveContains(filters.query))
        }.sorted { a, b in
            if filters.frequentFirst && a.corrections != b.corrections { return a.corrections > b.corrections }
            return a.term.localizedStandardCompare(b.term) == .orderedAscending
        }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Picker("Show", selection: $filters.scope) {
                    ForEach(["All terms", "Custom", "Learned"], id: \.self) { Text($0) }
                }.labelsHidden().frame(width: 155)
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search vocabulary", text: $filters.query).textFieldStyle(.plain)
                    if !filters.query.isEmpty {
                        Button { filters.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 9).padding(.vertical, 6)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                Button {
                    edit(nil)
                    filters.scope = "All terms"
                    filters.query = ""
                } label: { Label("Add Term", systemImage: "plus") }
                    .buttonStyle(.borderedProminent).keyboardShortcut("n")
            }
            .padding(.horizontal, 22).padding(.vertical, 14)
            HStack(spacing: 12) {
                Button { filters.frequentFirst = false } label: {
                    HStack { Text("Term"); if !filters.frequentFirst { Image(systemName: "chevron.up") } }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Text("Source").frame(width: 136, alignment: .leading)
                Button { filters.frequentFirst.toggle() } label: {
                    HStack { Text("Corrections"); if filters.frequentFirst { Image(systemName: "chevron.down") } }
                }.frame(width: 110)
                Color.clear.frame(width: 72, height: 1)
            }
            .buttonStyle(.plain).font(.callout.weight(.medium)).foregroundStyle(.secondary)
            .padding(.horizontal, 24).padding(.bottom, 8)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visible) { row in
                        VocabularyRow(row: row, edit: { edit(row.term) }, remove: { remove(row.term) })
                        Divider().padding(.leading, 24)
                    }
                }
            }
            .background(.background)
            .overlay {
                if visible.isEmpty {
                    ContentUnavailableView(rows.isEmpty ? "Build your vocabulary" : "No matching terms",
                                           systemImage: rows.isEmpty ? "book.closed" : "magnifyingglass",
                                           description: Text(rows.isEmpty ? "Add a custom term or correct a dictation." : "Try another search or filter."))
                }
            }
            Divider()
            HStack {
                Text("\(visible.count) of \(rows.count) terms").monospacedDigit()
                Spacer()
                Text("Corrections count your edits to dictated text.")
            }
            .font(.callout).foregroundStyle(.secondary)
            .padding(.horizontal, 22).padding(.vertical, 12)
        }
        .frame(minWidth: 710, minHeight: 420)
        .background(Color(nsColor: .windowBackgroundColor))
    }


}

private struct VocabularyRow: View {
    let row: Vocabulary.Row
    let edit: () -> Void
    let remove: () -> Void


    private var tint: Color {
        switch row.corrections {
        case 0: return .secondary
        case 1: return .green
        case 2: return .orange
        default: return .red
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(row.term).fontWeight(.medium).frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            Text(row.source).foregroundStyle(.secondary).frame(width: 136, alignment: .leading)
            HStack(spacing: 6) {
                Circle().fill(tint).frame(width: 7, height: 7)
                Text("\(row.corrections)").monospacedDigit().fontWeight(.medium)
            }
            .padding(.horizontal, 10).padding(.vertical, 3).background(tint.opacity(0.11), in: Capsule())
            .frame(width: 110).accessibilityElement(children: .ignore)
            .help("\(row.corrections) user edits")
            .accessibilityLabel("\(row.corrections) user edits")
            HStack(spacing: 8) {
                Button(action: edit) { Image(systemName: "pencil").frame(width: 26, height: 24).contentShape(Rectangle()) }
                    .help("Edit term").accessibilityLabel("Edit \(row.term)")
                Button(action: remove) { Image(systemName: "trash").frame(width: 26, height: 24).contentShape(Rectangle()) }
                    .help("Delete term").accessibilityLabel("Delete \(row.term)")
            }.buttonStyle(.borderless).frame(width: 72)
        }
        .padding(.vertical, 8).padding(.horizontal, 24)

    }
}
