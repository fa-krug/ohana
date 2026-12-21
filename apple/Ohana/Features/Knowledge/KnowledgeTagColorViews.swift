import SwiftUI

/// How the app draws and names Finder's tag colors (`TagColor`, shared with the Files extension).
extension TagColor {
    var color: Color {
        switch self {
        case .gray: .gray
        case .green: .green
        case .purple: .purple
        case .blue: .blue
        case .yellow: .yellow
        case .red: .red
        case .orange: .orange
        }
    }

    var name: LocalizedStringKey {
        switch self {
        case .gray: "Gray"
        case .green: "Green"
        case .purple: "Purple"
        case .blue: "Blue"
        case .yellow: "Yellow"
        case .red: "Red"
        case .orange: "Orange"
        }
    }
}

/// A tag's icon: filled in its color, else the plain outline.
struct KnowledgeTagIcon: View {
    var color: TagColor?

    var body: some View {
        if let color {
            Image(systemName: "tag.fill").foregroundStyle(color.color).accessibilityHidden(true)
        } else {
            Image(systemName: "tag").accessibilityHidden(true)
        }
    }
}

/// The colors to pick from for a tag, Finder's order, with None first; the current one ticked.
struct KnowledgeTagColorMenu: View {
    var current: TagColor?
    var pick: (TagColor?) -> Void

    var body: some View {
        Menu("Color", systemImage: "paintpalette") {
            Picker("Color", selection: Binding(get: { current }, set: { pick($0) })) {
                Label("None", systemImage: "circle.slash").tag(TagColor?.none)
                ForEach(TagColor.allCases, id: \.self) { color in
                    Label {
                        Text(color.name)
                    } icon: {
                        Image(systemName: "circle.fill").foregroundStyle(color.color, color.color)
                            .accessibilityHidden(true)
                    }
                    .tag(TagColor?.some(color))
                }
            }
            .pickerStyle(.inline)
        }
    }
}
