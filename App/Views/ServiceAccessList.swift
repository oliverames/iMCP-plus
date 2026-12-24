import SwiftUI

/// The choice of which services one AI app may use: every service, or only the ones that are switched on here.
///
/// The app's settings and the approval window share it. It only narrows what iMCP+ allows, so a service that is off
/// in iMCP+ is dimmed and says so, and can still be chosen for when it is turned on.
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
    /// The approval window can't scroll as a whole, so there the switches scroll by themselves.
    var maximumListHeight: CGFloat?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Services", selection: isLimited) {
                Text("All services").tag(false)
                Text("Only the ones I choose").tag(true)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()

            if services != nil {
                if let maximumListHeight {
                    ScrollView { switches.padding(.trailing, 12) }
                        .frame(height: min(maximumListHeight, CGFloat(items.count) * 32))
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

    private var switches: some View {
        VStack(spacing: 10) {
            ForEach(items) { item in
                HStack(spacing: 8) {
                    ServiceIcon(config: item.config, isOn: item.isOn, size: 22)
                    Text(item.name)
                        .font(.callout)
                        .lineLimit(1)
                    if !item.isOn {
                        Text("Off in iMCP+")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Toggle(item.name, isOn: isChosen(item))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .frame(minHeight: 22)
                .accessibilityElement(children: .combine)
            }
        }
    }

    private var note: String {
        services == nil
            ? "Includes services that you turn on later."
            : "New tools in these services are included. New services aren’t."
    }

    /// Choosing starts from the services that the app can use now, so the first switch takes one away.
    private var isLimited: Binding<Bool> {
        Binding(
            get: { services != nil },
            set: { limited in
                guard limited != (services != nil) else { return }
                services = limited ? Set(items.filter(\.isOn).map(\.id)) : nil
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
