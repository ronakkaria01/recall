import AppKit
import RecallCore
import SwiftUI

/// A path typed by hand or picked with the system open panel.
struct PathField: View {
    let title: String
    @Binding var path: String
    var prompt = "~/"
    var folders = false
    var files = true
    var start: String?
    /// Called when the user has finished: Return, leaving the field, or picking something.
    var onCommit: () -> Void = {}
    @FocusState private var focused: Bool

    var body: some View {
        LabeledContent(title) {
            HStack {
                TextField(title, text: $path, prompt: Text(prompt)).labelsHidden().font(
                    .body.monospaced()
                ).focused($focused).onSubmit(onCommit).onChange(of: focused) {
                    if !focused { onCommit() }
                }
                Button("Choose…") {
                    if let url = choose() {
                        path = url.path.abbreviatingHome
                        onCommit()
                    }
                }
            }
        }
    }

    private func choose() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = folders
        panel.canChooseFiles = files
        panel.showsHiddenFiles = true
        if let start { panel.directoryURL = URL(fileURLWithPath: start) }
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// A whole number with a unit, stored as one integer in the smallest unit.
struct IntervalField: View {
    enum Scale {
        case seconds, minutes

        var units: [(name: String, size: Int)] {
            self == .seconds
                ? [("seconds", 1), ("minutes", 60), ("hours", 3600)]
                : [("minutes", 1), ("hours", 60), ("days", 1440), ("weeks", 10_080)]
        }
    }

    let title: String
    @Binding var value: Int
    let scale: Scale
    @State private var unit: Int

    init(_ title: String, value: Binding<Int>, scale: Scale) {
        self.title = title
        _value = value
        self.scale = scale
        _unit = State(
            initialValue: scale.units.map(\.size).last { value.wrappedValue % $0 == 0 } ?? 1)
    }

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField(
                    title,
                    value: Binding {
                        value / unit
                    } set: {
                        value = clamped($0) * unit
                    }, format: .number
                ).labelsHidden().multilineTextAlignment(.trailing).frame(width: 60)
                Picker(
                    "Unit",
                    selection: Binding {
                        unit
                    } set: {
                        value = clamped(value / unit) * $0
                        unit = $0
                    }
                ) {
                    ForEach(scale.units, id: \.size) {
                        Text(value / unit == 1 ? String($0.name.dropLast()) : $0.name).tag($0.size)
                    }
                }.labelsHidden().fixedSize()
            }
        }
    }

    // Keeps the multiplication from overflowing. The real limits are checked by the task itself.
    private func clamped(_ number: Int) -> Int { min(max(number, 1), 1_000_000) }
}

struct MultilineField: View {
    let title: String
    @Binding var text: String
    var monospaced = false
    var height: CGFloat = 64

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            TextEditor(text: $text).font(monospaced ? .body.monospaced() : .body)
                .scrollContentBackground(.hidden).padding(5).frame(
                    minHeight: height, maxHeight: height * 3
                ).fixedSize(horizontal: false, vertical: true)
                .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
                .accessibilityLabel(title)
        }
    }
}

struct Word: Identifiable, Sendable {
    let id = UUID()
    var text = ""
}

/// One field per entry, so an entry with spaces in it is never split.
struct WordList: View {
    @Binding var words: [Word]
    let noun: String
    var prompt = ""

    var body: some View {
        ForEach($words) { $word in
            LabeledContent("\(noun) \((words.firstIndex { $0.id == word.id } ?? 0) + 1)") {
                HStack {
                    TextField(noun, text: $word.text, prompt: Text(prompt)).labelsHidden().font(
                        .body.monospaced())
                    Button("Remove \(noun.lowercased())", systemImage: "minus.circle") {
                        words.removeAll { $0.id == word.id }
                    }.labelStyle(.iconOnly).buttonStyle(.borderless).help(
                        "Remove \(noun.lowercased())")
                }
            }
        }
        Button("Add \(noun.lowercased())", systemImage: "plus") { words.append(Word()) }
            .buttonStyle(.borderless)
    }
}

extension Binding where Value == String? {
    /// An empty field means "not set".
    var orEmpty: Binding<String> {
        Binding<String> {
            wrappedValue ?? ""
        } set: {
            wrappedValue = $0.isEmpty ? nil : $0
        }
    }
}
