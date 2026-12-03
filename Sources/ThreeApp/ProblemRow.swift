import SwiftUI

/// A message under the control it's about: the warning icon when it's a problem, the text, then anything trailing
/// such as a fix or a dismiss button. Use it for inline errors and hints, so they share one layout.
struct ProblemRow<Trailing: View>: View {
    let message: String
    var isProblem = true
    @ViewBuilder var trailing: () -> Trailing

    init(_ message: String, isProblem: Bool = true, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.message = message
        self.isProblem = isProblem
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
            if isProblem { Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Theme.overrun) }
            Text(message).fixedSize(horizontal: false, vertical: true)
            trailing()
        }
    }
}

extension ProblemRow where Trailing == EmptyView {
    init(_ message: String, isProblem: Bool = true) {
        self.init(message, isProblem: isProblem) { EmptyView() }
    }
}

/// The last thing that went wrong, with a way to wave it off. Shown wherever an action can fail.
struct ErrorNote: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let error = model.error {
            ProblemRow(error) {
                Spacer(minLength: Space.xs)
                Button { model.error = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss error")
            }
            .font(Typo.body)
        }
    }
}
