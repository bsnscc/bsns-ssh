import Foundation

/// The wire format used by iOS 1.2 for both local preferences and backups.
struct TerminalMacro: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var sequence: String
    var favorite: Bool?
    var host: String?

    func applies(to hostname: String) -> Bool {
        let scope = (host ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return scope.isEmpty || scope.caseInsensitiveCompare(hostname) == .orderedSame
    }

    var bytes: [UInt8] { KeySequence.bytes(for: sequence, fallback: []) }
}

enum TerminalMacros {
    static let key = "input.macros"
    static let examples: [(name: String, sequence: String)] = [
        ("tmux windows", "C-b w"),
        ("tmux buffers", "C-b ="),
        ("tmux copy mode", "C-b ["),
        ("tmux next window", "C-b n"),
        ("tmux previous window", "C-b p"),
    ]
    private static let initial = [TerminalMacro(name: "tmux windows", sequence: "C-b w")]

    static func decode(_ stored: String) -> [TerminalMacro] {
        (try? JSONDecoder().decode([TerminalMacro].self, from: Data(stored.utf8))) ?? initial
    }

    static func encode(_ macros: [TerminalMacro]) throws -> String {
        String(decoding: try JSONEncoder().encode(macros), as: UTF8.self)
    }

    /// No stored list means the built-in example. A stored empty list means
    /// the user deleted everything and must round-trip as an empty array.
    static func saved(in defaults: UserDefaults) -> [TerminalMacro]? {
        guard let raw = defaults.string(forKey: key) else { return nil }
        return try? JSONDecoder().decode([TerminalMacro].self, from: Data(raw.utf8))
    }

    static func preview(_ bytes: [UInt8]) -> String {
        var parts: [String] = []
        var text: [UInt8] = []
        func flush() {
            guard !text.isEmpty else { return }
            parts.append("Text: " + String(decoding: text, as: UTF8.self))
            text.removeAll(keepingCapacity: true)
        }
        for byte in bytes {
            switch byte {
            case 0x00...0x20, 0x7f:
                flush()
                switch byte {
                case 0: parts.append("Ctrl-@")
                case 9: parts.append("Tab")
                case 10: parts.append("Line feed")
                case 13: parts.append("Enter")
                case 27: parts.append("Esc")
                case 32: parts.append("Space")
                case 127: parts.append("Delete")
                case 1...26: parts.append("Ctrl-" + String(UnicodeScalar(byte + 64)))
                default: parts.append(String(format: "Byte 0x%02X", byte))
                }
            default:
                text.append(byte)
            }
        }
        flush()
        return parts.joined(separator: " · ")
    }
}

#if os(iOS)
import SwiftUI

struct TerminalMacrosView: View {
    @AppStorage(TerminalMacros.key) private var stored = ""
    @State private var editing: TerminalMacro?
    @State private var saveError: String?

    private var macros: [TerminalMacro] { TerminalMacros.decode(stored) }

    var body: some View {
        List {
            Section {
                ForEach(macros) { macro in
                    Button { editing = macro } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(macro.name)
                                if macro.favorite == true {
                                    Image(systemName: "star.fill").foregroundStyle(.secondary)
                                        .accessibilityLabel("Pinned")
                                }
                            }
                            .foregroundStyle(.primary)
                            Text(macro.sequence)
                                .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                            if let host = macro.host, !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text(host).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .onDelete { offsets in
                    var updated = macros
                    updated.remove(atOffsets: offsets)
                    save(updated)
                }
                .onMove { offsets, destination in
                    var updated = macros
                    updated.move(fromOffsets: offsets, toOffset: destination)
                    save(updated)
                }
            } header: {
                Text("Your macros")
            } footer: {
                Text("Use Edit to reorder or delete. Favorites appear above the terminal keyboard. Macros send immediately to the active terminal.")
            }
            Button { editing = TerminalMacro(name: "", sequence: "") } label: {
                Label("Add macro", systemImage: "plus")
            }
        }
        .navigationTitle("Macros")
        .toolbar { EditButton() }
        .sheet(item: $editing) { macro in
            MacroEditor(macro: macro) { replacement in
                var updated = macros
                if let index = updated.firstIndex(where: { $0.id == replacement.id }) {
                    updated[index] = replacement
                } else {
                    updated.append(replacement)
                }
                save(updated)
            }
        }
        .alert("Couldn't save macros", isPresented: Binding(
            get: { saveError != nil }, set: { if !$0 { saveError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
    }

    private func save(_ macros: [TerminalMacro]) {
        do { stored = try TerminalMacros.encode(macros) }
        catch { saveError = error.localizedDescription }
    }
}

private struct MacroEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var macro: TerminalMacro
    let save: (TerminalMacro) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $macro.name)
                    TextField("Key sequence", text: $macro.sequence, axis: .vertical)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Toggle("Pin to terminal", isOn: Binding(
                        get: { macro.favorite == true }, set: { macro.favorite = $0 }
                    ))
                } footer: {
                    Text("Separate keys with spaces. Use Space for a typed space and Enter to execute a command. Example: echo Space hello Enter.")
                }
                Section("Preview") {
                    Text(macro.bytes.isEmpty ? "Enter a sequence to preview it." : TerminalMacros.preview(macro.bytes))
                        .font(.callout.monospaced()).foregroundStyle(.secondary)
                }
                Section {
                    TextField("Host (optional)", text: Binding(
                        get: { macro.host ?? "" }, set: { macro.host = $0 }
                    ))
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                } footer: {
                    Text("Leave Host empty for every connection, or enter the exact hostname or address used to connect.")
                }
                Section("tmux examples") {
                    ForEach(TerminalMacros.examples, id: \.name) { example in
                        Button {
                            if macro.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                macro.name = example.name
                            }
                            macro.sequence = example.sequence
                        } label: {
                            HStack {
                                Text(example.name)
                                Spacer()
                                Text(example.sequence).monospaced().foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Macro")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        var updated = macro
                        updated.name = updated.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        updated.sequence = updated.sequence.trimmingCharacters(in: .whitespacesAndNewlines)
                        let host = (updated.host ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        updated.host = host.isEmpty ? nil : host
                        save(updated)
                        dismiss()
                    }
                    .disabled(macro.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || macro.bytes.isEmpty)
                }
            }
        }
    }
}
#endif
