import SwiftUI

/// The one strip of controls. It sits under the paper and changes with what the paper can do.
@MainActor final class ControlsModel: ObservableObject {
    enum Mode: Equatable { case none, hanging, loose(blank: Bool) }
    @Published var mode = Mode.none
    @Published var shown = false
    var tear: () -> Void = {}
    var copy: () -> Void = {}
    var save: () -> Void = {}
    var toss: () -> Void = {}
}

struct Controls: View {
    @ObservedObject var model: ControlsModel

    var body: some View {
        Group {
            switch model.mode {
            case .none: EmptyView()
            case .hanging:
                strip { key("Tear off", "Tear off this section (⌘↩)", model.tear) }
            case .loose(let blank):
                strip {
                    if !blank {
                        key("Copy", "Copy the text (⌘C)", model.copy)
                        key("Save", "Save as text or picture (⌘S)", model.save)
                    }
                    key("Toss", "Crumple it up (⌫)", model.toss)
                }
            }
        }
        .fixedSize()
        .padding(10)
        .scaleEffect(model.shown ? 1 : 0.9, anchor: .top)
        .opacity(model.shown ? 1 : 0)
        .animation(.spring(response: 0.28, dampingFraction: 0.78), value: model.shown)
    }

    @ViewBuilder private func strip<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        let row = HStack(spacing: 2) { content() }.padding(4)
        if #available(macOS 26, *) {
            row.glassEffect(.regular, in: .capsule)
        } else {
            row.background(.regularMaterial, in: Capsule()).shadow(color: .black.opacity(0.2), radius: 6, y: 3)
        }
    }

    private func key(_ title: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(StripButton()).help(help)
    }
}

private struct StripButton: ButtonStyle {
    @State private var over = false
    func makeBody(configuration c: Configuration) -> some View {
        c.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 13).padding(.vertical, 6)
            .background(Capsule().fill(.primary.opacity(c.isPressed ? 0.20 : over ? 0.11 : 0)))
            .contentShape(Capsule())
            .onHover { over = $0 }
    }
}
