import SwiftUI

/// The names a sheet asks for: both sequences when a project gets its second, or one for Rename.
@MainActor
final class SequenceNaming: ObservableObject {
    let message: String
    let labels: [String]
    let confirmTitle: String
    @Published var names: [String]

    init(message: String, labels: [String], names: [String], confirmTitle: String) {
        self.message = message
        self.labels = labels
        self.names = names
        self.confirmTitle = confirmTitle
    }

    var trimmed: [String] { names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } }

    var canConfirm: Bool { !trimmed.contains("") }
}

struct SequenceNamingSheet: View {
    @ObservedObject var naming: SequenceNaming
    /// True for Return (with names), false for Cancel.
    let close: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(naming.message).font(.headline)
            ForEach(naming.labels.indices, id: \.self) { i in
                HStack {
                    Text(naming.labels[i]).frame(width: 90, alignment: .trailing).foregroundStyle(.secondary)
                    TextField("", text: $naming.names[i]).textFieldStyle(.roundedBorder).frame(width: 260)
                        .onSubmit { if naming.canConfirm { close(true) } }
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { close(false) }.keyboardShortcut(.cancelAction)
                Button(naming.confirmTitle) { close(true) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!naming.canConfirm)
            }
            .padding(.top, 4)
        }
        .padding(18)
    }
}
