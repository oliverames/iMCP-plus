import SwiftUI

/// The choice of which services one AI app may use: every service, or only the ones that are switched on here.
///
/// The app's settings and the approval window share it. It only narrows what iMCP+ allows, so a service that is off
/// in iMCP+ is gray and says so, and can still be chosen for when it is turned on.
struct ServiceAccessList: View {
    /// A service as the list shows it. It holds no service, because creating one can start it.
    struct Item: Identifiable {
        let id: String
        let name: String
        let config: ServiceConfig
        let isOn: Bool

        init(_ config: ServiceConfig) {
            id = config.id
            name = config.name
            self.config = config
            isOn = config.binding.wrappedValue
        }
    }

    let items: [Item]
    /// The IDs of the chosen services, or `nil` for every service.
    @Binding var services: Set<String>?
    /// Settings has room for two columns.
    var columns = 1
    /// The approval window can't scroll as a whole, so there the switches scroll by themselves.
    var maximumListHeight: CGFloat?

    private static let rowHeight: CGFloat = 22
    private static let rowSpacing: CGFloat = 10

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            row {
                Text("All services")
            } toggle: {
                Toggle("All services", isOn: includesAll)
            }
            if services != nil {
                Divider()
                if let maximumListHeight {
                    ScrollView { switches }
                        .frame(height: min(maximumListHeight, listHeight))
                } else {
                    switches
                }
            }
            Text(note)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The switches read down each column, as in the Setup Assistant.
    private var switches: some View {
        let perColumn = (items.count + columns - 1) / columns
        return HStack(alignment: .top, spacing: 28) {
            ForEach(0 ..< columns, id: \.self) { column in
                VStack(spacing: Self.rowSpacing) {
                    ForEach(items.dropFirst(column * perColumn).prefix(perColumn)) { item in
                        row {
                            ServiceIcon(config: item.config, isOn: item.isOn, size: Self.rowHeight)
                            Text(item.name)
                                .lineLimit(1)
                            if !item.isOn {
                                Text("Off")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } toggle: {
                            Toggle(item.name, isOn: isChosen(item))
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func row(
        @ViewBuilder label: () -> some View,
        @ViewBuilder toggle: () -> some View
    ) -> some View {
        HStack(spacing: 8) {
            label()
            Spacer(minLength: 4)
            toggle()
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .font(.callout)
        .frame(minHeight: Self.rowHeight)
        .accessibilityElement(children: .combine)
    }

    private var listHeight: CGFloat {
        CGFloat(items.count) * (Self.rowHeight + Self.rowSpacing) - Self.rowSpacing
    }

    private var note: String {
        guard services != nil else { return "Includes services that you turn on later." }
        let later = "New tools in these services are included. New services aren’t."
        return items.allSatisfy(\.isOn) ? later : "\(later) A service marked Off is off in iMCP+."
    }

    /// Choosing starts from the services that the app can use now, so the first switch takes one away.
    private var includesAll: Binding<Bool> {
        Binding(
            get: { services == nil },
            set: { all in
                guard all != (services == nil) else { return }
                services = all ? nil : Set(items.filter(\.isOn).map(\.id))
            }
        )
    }

    private func isChosen(_ item: Item) -> Binding<Bool> {
        Binding(
            get: { services?.contains(item.id) ?? true },
            set: { isChosen in
                var chosen = services ?? Set(items.map(\.id))
                if isChosen { chosen.insert(item.id) } else { chosen.remove(item.id) }
                services = chosen
            }
        )
    }
}
