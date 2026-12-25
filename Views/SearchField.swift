import SwiftUI

/// A one-line filter with a button that clears it. Escape clears it too,
/// and closes the menu bar panel when it is already empty. It has no edge of
/// its own: put a divider below it, or wrap it in `FieldOutline`.
struct SearchField: View {
    let prompt: String
    @Binding var text: String
    let identifier: String

    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.secondaryText)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($isFocused)
                .accessibilityIdentifier(identifier)
            if !text.isEmpty {
                Button {
                    text = ""
                    isFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondaryText)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Clear")
                .accessibilityLabel("Clear")
            }
        }
        .frame(height: 26)
        // The field gets Escape before the panel does.
        .onExitCommand {
            if text.isEmpty {
                NSApp.windows.first { $0 is FloatingPanel && $0.isKeyWindow }?.close()
            } else {
                text = ""
            }
        }
    }
}

/// An edge for a text box whose fill can match the window behind it.
struct FieldOutline: ViewModifier {
    var increasedContrastColor = Color.secondaryText

    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content.overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(contrast == .increased ? increasedContrastColor : Color(nsColor: .separatorColor))
                .allowsHitTesting(false)
        }
    }
}

extension View {
    /// The rounded border style, with a visible edge on macOS 26 and later,
    /// where an empty box all but disappears. macOS 26 draws its own strong
    /// edge with Increase Contrast on, and macOS 27 doesn't.
    @ViewBuilder func outlinedTextField() -> some View {
        if #available(macOS 27, *) {
            textFieldStyle(.roundedBorder).modifier(FieldOutline())
        } else if #available(macOS 26, *) {
            textFieldStyle(.roundedBorder).modifier(FieldOutline(increasedContrastColor: .clear))
        } else {
            textFieldStyle(.roundedBorder)
        }
    }
}

extension ShapeStyle where Self == Color {
    /// For quiet text and icons, in place of `.secondary`.
    static var secondaryText: Color { Color(nsColor: .secondaryText) }
}
