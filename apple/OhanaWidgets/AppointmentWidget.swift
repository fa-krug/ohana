import SwiftUI
import WidgetKit

struct AppointmentWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetStore.appointmentKind, provider: OhanaProvider()) { entry in
            AppointmentView(entry: entry)
        }
        .configurationDisplayName("Appointment found")
        .description("The earliest appointment your searches found.")
        .supportedFamilies(families(home: [.systemSmall, .systemMedium],
                                    lockScreen: [.rectangular, .inline]))
    }
}

struct AppointmentView: View {
    @Environment(\.widgetFamily) private var family
    let entry: OhanaEntry

    var body: some View {
        content
            .containerBackground(for: .widget) { WidgetBackground(tint: ModuleTint.appointments) }
    }

    @ViewBuilder
    private var content: some View {
        if let snapshot = entry.snapshot {
            let finds = snapshot.appointmentsEnabled ? snapshot.finds(after: entry.date) : []
            if family.isInline {
                if let find = finds.first {
                    Label { Text(verbatim: "\(find.doctorName) · \(Self.slot(find.slot))").privacySensitive() } icon: {
                        Image(systemName: "stethoscope").accessibilityHidden(true)
                    }
                } else {
                    Label("Nothing found yet", systemImage: "stethoscope")
                }
            } else if family.isRectangular {
                VStack(alignment: .leading, spacing: 1) {
                    AppointmentHeading(searchName: finds.first?.searchName)
                    if let find = finds.first {
                        Group {
                            Text(Self.slot(find.slot)).font(.caption.weight(.semibold)).monospacedDigit()
                            Text(find.doctorName).font(.caption).lineLimit(1)
                        }
                        .privacySensitive()
                    } else {
                        empty(snapshot).font(.caption)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .widgetURL(WidgetLink.find(snapshot, finds.first))
            } else if family == .systemMedium {
                VStack(alignment: .leading, spacing: 6) {
                    header(finds)
                    if finds.isEmpty {
                        empty(snapshot).font(.subheadline)
                    } else {
                        ForEach(finds.prefix(3)) { find in
                            Link(destination: WidgetLink.find(snapshot, find)) { row(find) }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .widgetURL(WidgetLink.find(snapshot, nil))
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    header(finds)
                    Spacer(minLength: 0)
                    if let find = finds.first {
                        Group {
                            Text(find.slot.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)))
                                .font(.subheadline.weight(.medium))
                            Text(find.slot.formatted(.dateTime.hour().minute()))
                                .font(.title.weight(.bold))
                                .monospacedDigit()
                                .foregroundStyle(ModuleTint.appointments)
                                .widgetAccentable()
                            Text(find.doctorName).font(.caption).lineLimit(2)
                            Text(find.searchName).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .privacySensitive()
                    } else {
                        empty(snapshot).font(.subheadline)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .widgetURL(WidgetLink.find(snapshot, finds.first))
            }
        } else if family.isInline {
            Label { Text(verbatim: "Ohana") } icon: { Image(systemName: "stethoscope").accessibilityHidden(true) }
        } else {
            WidgetMessage(state: entry.state, compact: family.isRectangular)
        }
    }

    private func header(_ finds: [WidgetSnapshot.Find]) -> some View {
        WidgetHeader(title: finds.count > 1 ? Text("Appointments found")
                        : finds.isEmpty ? Text("Appointments") : Text("Appointment found"),
                     systemImage: "stethoscope", tint: ModuleTint.appointments)
    }

    private func row(_ find: WidgetSnapshot.Find) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Self.slot(find.slot))
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(ModuleTint.appointments)
                .widgetAccentable()
            Text(verbatim: "\(find.doctorName) · \(find.searchName)")
                .font(.subheadline)
                .lineLimit(1)
        }
        .privacySensitive()
    }

    private func empty(_ snapshot: WidgetSnapshot) -> some View {
        Text(snapshot.appointmentsEnabled ? "Nothing found yet" : "Appointments are turned off on this server.")
            .foregroundStyle(.secondary)
    }

    /// "Tue 4 Nov, 09:30".
    static func slot(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())
    }
}

/// The Lock Screen's heading: the search's name (what kind of doctor), "Appointment found" where that is
/// hidden.
private struct AppointmentHeading: View {
    let searchName: String?
    @Environment(\.redactionReasons) private var redaction

    var body: some View {
        Group {
            if let searchName, !redaction.contains(.privacy) {
                Text(searchName).privacySensitive()
            } else if searchName == nil {
                Text("Appointments")
            } else {
                Text("Appointment found")
            }
        }
        .font(.headline)
        .lineLimit(1)
        .widgetAccentable()
    }
}
