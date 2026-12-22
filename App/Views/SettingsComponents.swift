import AppKit
import SwiftUI

// Small pieces that every Settings tab shares, so the tabs look alike:
// a leading icon, a short title with one line beneath, and a status badge.

/// A symbol in a small tinted rounded square, as in System Settings.
struct SettingsIcon: View {
    let symbol: String
    var color: Color = .accentColor
    var size: CGFloat = 32

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.5, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// An AI app's logo in Apple's app icon shape, or its symbol when it has no artwork.
struct ClientLogo: View {
    let client: KnownClient
    var size: CGFloat = 32

    var body: some View {
        if let asset = client.logoAsset {
            // The App Store artwork is a full square. Apple's app icon shape has a corner
            // radius of 22.37 percent of its width, with continuous corners.
            Image(asset)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous))
                .accessibilityHidden(true)
        } else {
            SettingsIcon(symbol: client.symbol, color: .gray, size: size)
        }
    }
}

/// The logo of the client that a name belongs to, or `fallback` for any other client.
struct ClientIdentityIcon<Fallback: View>: View {
    let name: String
    var size: CGFloat = 32
    @ViewBuilder var fallback: () -> Fallback

    var body: some View {
        if let client = KnownClient.match(name: name) {
            ClientLogo(client: client, size: size)
        } else {
            fallback()
        }
    }
}

/// A short status in a capsule.
struct StatusBadge: View {
    enum Kind {
        case good, attention, neutral, bad

        var color: Color {
            switch self {
            case .good: .green
            case .attention: .orange
            case .neutral: .secondary
            case .bad: .red
            }
        }

        /// The color of the text. On the badge's own tint, the system colors are too light to read in light mode.
        func textColor(in colorScheme: ColorScheme) -> Color {
            guard colorScheme == .light else { return color }
            return switch self {
            case .good: Color(red: 0.10, green: 0.42, blue: 0.18)
            case .attention: Color(red: 0.58, green: 0.28, blue: 0)
            case .neutral: color
            case .bad: Color(red: 0.70, green: 0, blue: 0.05)
            }
        }
    }

    let text: String
    var kind: Kind = .neutral
    var symbol: String?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 3) {
            if let symbol {
                Image(systemName: symbol)
            }
            Text(text)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(kind.textColor(in: colorScheme))
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(kind.color.opacity(0.14), in: Capsule())
        .fixedSize()
    }
}

/// A row that opens to show more beneath it. The arrow sits at the trailing edge, so the row's icon lines up
/// with every other row; a `DisclosureGroup` puts its arrow at the leading edge and pushes the icon right.
struct ExpandableRow<Label: View, Content: View>: View {
    /// What the row is about, which VoiceOver says with the arrow.
    let name: String
    @Binding var isExpanded: Bool
    @ViewBuilder var label: () -> Label
    @ViewBuilder var content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                label()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: toggle)
                Button(action: toggle) {
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(name) details")
                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            }
            if isExpanded {
                content()
            }
        }
    }

    private func toggle() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { isExpanded.toggle() }
    }
}

/// The label of a row: an icon, a title, and at most one short line beneath.
/// A line that is cut off shows in full under the pointer. `subtitleLines` is for text that must be read here,
/// such as why something failed.
struct RowLabel<Icon: View>: View {
    let title: String
    var subtitle: String?
    var subtitleLines = 1
    @ViewBuilder var icon: () -> Icon

    var body: some View {
        HStack(spacing: 10) {
            icon()
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(subtitleLines)
                        // An address or a path keeps both ends. A sentence keeps its start.
                        .truncationMode(subtitle.contains("/") && subtitleLines == 1 ? .middle : .tail)
                        .fixedSize(horizontal: false, vertical: subtitleLines > 1)
                        .help(subtitle)
                }
            }
        }
    }
}

/// A single centered symbol and one line, for a list with nothing in it.
struct EmptyRow: View {
    let symbol: String
    let text: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(.tertiary)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }
}

/// The filter above a long list of tools, as in Terminal's settings.
struct ToolFilterField: View {
    @Binding var filter: String
    let hasMatches: Bool

    var body: some View {
        TextField("Filter by name", text: $filter, prompt: Text("Filter by name"))
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
        if !hasMatches {
            Text("No tool matches “\(filter)”.").foregroundStyle(.secondary)
        }
    }
}

extension [Tool] {
    func matching(_ filter: String) -> [Tool] {
        self.filter {
            ToolFilter.matches(
                title: $0.annotations.title ?? ToolTitle.from($0.name),
                name: $0.name,
                filter: filter
            )
        }
    }
}

/// A button that copies text and says so for two seconds. It keeps its width, so the row doesn't move.
struct CopyButton: View {
    var title = "Copy"
    /// What VoiceOver says instead of the title, when the title doesn't say what is copied.
    var accessibilityName: String?
    let text: String
    @State private var copies = 0
    @State private var isCopied = false

    var body: some View {
        Button {
            copyToSettingsPasteboard(text)
            copies += 1
        } label: {
            ZStack {
                Text(title).opacity(isCopied ? 0 : 1)
                Text("Copied").opacity(isCopied ? 1 : 0)
            }
        }
        .accessibilityLabel(accessibilityName ?? title)
        .task(id: copies) {
            guard copies > 0 else { return }
            isCopied = true
            try? await Task.sleep(for: .seconds(2))
            // Another press starts the two seconds again.
            if !Task.isCancelled { isCopied = false }
        }
    }
}

/// Copies text, plays the system's copy sound, and tells VoiceOver.
@MainActor
func copyToSettingsPasteboard(_ string: String) {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(string, forType: .string)
    _ = NSSound.play(.pop)
    AccessibilityNotification.Announcement("Copied").post()
}
