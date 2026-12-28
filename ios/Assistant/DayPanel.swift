import SwiftUI

struct CalendarSnapshot {
    let events: [ScheduleEvent]
    let updated: Date?
    let warning: String?

    init(_ payload: [String: Any] = [:]) {
        events = ScheduleEvent.read(payload)
        updated = parseDate(payload["fetched_at"])
        let calendars = payload["calendars"] as? [[String: Any]] ?? []
        if let error = payload["error"] as? String, !error.isEmpty {
            warning = error
        } else if calendars.isEmpty {
            warning = "Calendar unavailable."
        } else if calendars.contains(where: { $0["more_available"] as? Bool == true }) {
            warning = "Only part of your calendar is available."
        } else {
            warning = nil
        }
    }

    func events(on day: Date) -> [ScheduleEvent] {
        guard let bounds = Calendar.current.dateInterval(of: .day, for: day) else { return [] }
        return events.filter { $0.start < bounds.end && $0.end > bounds.start }
    }

    func nextEvent(after day: Date) -> (offset: Int, event: ScheduleEvent)? {
        let calendar = Calendar.current
        guard let end = calendar.dateInterval(of: .day, for: day)?.end,
              let event = events.first(where: { $0.start >= end }),
              let index = calendar.dateComponents([.day], from: calendar.startOfDay(for: .now),
                                                  to: calendar.startOfDay(for: event.start)).day,
              (1..<7).contains(index) else { return nil }
        return (index, event)
    }
}

struct DayPanel: View {
    @ObservedObject var chat: Chat
    @Environment(\.dismiss) private var dismiss
    private enum Page: String, CaseIterable { case schedule = "Schedule", reminders = "Reminders", plans = "Plans" }
    @State private var page = Page.schedule
    @State private var offset = 0
    @State private var reminderGroup = "Today"
    @State private var planGroup = "current"
    @State private var showNotices = false
    @State private var showDetails = false

    private var day: Date { Calendar.current.date(byAdding: .day, value: offset, to: .now) ?? .now }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                switch page {
                case .schedule:
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Text(offset == 0 ? "Today" : day.formatted(.dateTime.weekday(.wide)))
                        Text(day.formatted(.dateTime.month(.abbreviated).day()))
                            .font(.body).foregroundStyle(.secondary)
                    }.accessibilityElement(children: .combine)
                case .reminders:
                    filter($reminderGroup, choices: ["Today", "Needs review", "Later"].map { ($0, $0) })
                case .plans:
                    filter($planGroup, choices: [("current", "Today"), ("review", "Needs review"),
                                                 ("upcoming", "Coming up"), ("finished", "Finished today")])
                }
                Spacer()
                actions
            }
            .font(.title2.bold())
            .padding(.leading, 22).padding(.trailing, 10).padding(.top, 14)

            if page == .schedule {
                WeekStrip(snapshot: chat.calendar, offset: $offset)
                    .padding(.horizontal, 12).padding(.vertical, 12)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch page {
                    case .schedule:
                        Agenda(snapshot: chat.calendar, day: day, offset: $offset)
                    case .reminders:
                        reminders
                    case .plans:
                        let plans = chat.plans.filter { $0.section == planGroup }
                        if plans.isEmpty { empty(planGroup == "current" ? "No plans for today" : "No plans here") }
                        else { PlanNotes.rows(plans) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22).padding(.vertical, 16)
            }
            .id("\(page.rawValue)-\(offset)-\(reminderGroup)-\(planGroup)")

            Picker("Day view", selection: $page) {
                ForEach(Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 20).padding(.vertical, 12)
        }
        .presentationBackground(Color(uiColor: .systemBackground))
        .sheet(isPresented: $showDetails) { DayDetails(chat: chat) }
        .sheet(isPresented: $showNotices) {
            NavigationStack {
                List(chat.attention) { item in
                    Button {
                        chat.discussNotification(kind: "notice", id: item.id, title: item.title)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.title).font(.headline)
                            Text(item.detail).font(.subheadline).foregroundStyle(.secondary)
                            Text("Talk about this").font(.subheadline).foregroundStyle(.tint)
                        }
                    }.buttonStyle(.plain)
                }
                .navigationTitle("What I noticed").navigationBarTitleDisplayMode(.inline)
            }
        }
    }

    private var actions: some View {
        Menu {
            Section {
                Button("Start morning", systemImage: "sun.horizon") { chat.startMorning(); dismiss() }
                Button("Review day", systemImage: "checklist") { chat.startReview(); dismiss() }
                    .disabled(!chat.draft.isEmpty)
            }.disabled(!chat.connected || chat.busy)
            if !chat.attention.isEmpty {
                Button("What I noticed", systemImage: "lightbulb") { showNotices = true }
            }
            Button("Sync and notifications", systemImage: "info.circle") { showDetails = true }
        } label: {
            Image(systemName: "ellipsis").font(.body.bold())
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel("Day options")
    }

    private func filter(_ selection: Binding<String>, choices: [(String, String)]) -> some View {
        Menu {
            Picker("Show", selection: selection) {
                ForEach(choices, id: \.0) { key, label in Text(label).tag(key) }
            }
        } label: {
            HStack(spacing: 7) {
                Text(choices.first { $0.0 == selection.wrappedValue }?.1 ?? "Today")
                Image(systemName: "chevron.down").font(.subheadline.bold()).foregroundStyle(.secondary)
            }.frame(minHeight: 44)
        }
        .buttonStyle(.plain).accessibilityIdentifier("Day filter")
    }

    private func empty(_ title: String) -> some View {
        Text(title).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 28)
    }

    @ViewBuilder private var reminders: some View {
        let items = chat.reminders.filter { $0.section == reminderGroup }
        if !chat.reminderStatus.isEmpty { Text(chat.reminderStatus).font(.caption).foregroundStyle(.secondary) }
        if items.isEmpty { empty(reminderGroup == "Today" ? "No reminders for today" : "No reminders here") }
        ForEach(items) { item in
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 10) {
                    if !item.context.isEmpty { Text(item.context).font(.callout).foregroundStyle(.secondary) }
                    if item.alarmAt != nil { AlarmStatusView(alarms: chat.alarms, reminderID: item.id, retry: chat.syncAlarms) }
                    if let next = item.next { Text("Next check: " + next.formatted(date: .abbreviated, time: .shortened)).font(.caption) }
                    ViewThatFits(in: .horizontal) {
                        HStack { reminderActions(item) }
                        VStack(alignment: .leading) { reminderActions(item) }
                    }
                    .font(.subheadline).buttonStyle(.bordered)
                    .disabled(chat.pendingReminderIDs.contains(item.id))
                }.padding(.top, 8).frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                    if item.severity != "normal" { Text(item.severity.capitalized + " importance").font(.caption).foregroundStyle(.secondary) }
                }.frame(minHeight: 44)
            }.tint(.primary)
        }
    }

    @ViewBuilder private func reminderActions(_ item: ReminderItem) -> some View {
        Button("Done") { chat.reminderAction(item, action: "done") }
        Button("In an hour") { chat.reminderAction(item, action: "snooze") }
        Button("Dismiss", role: .destructive) { chat.reminderAction(item, action: "cancel") }
    }
}

private struct WeekStrip: View {
    let snapshot: CalendarSnapshot
    @Binding var offset: Int

    var body: some View {
        HStack(spacing: 0) {
            ForEach(0..<7, id: \.self) { index in
                let day = Calendar.current.date(byAdding: .day, value: index, to: .now) ?? .now
                let selected = index == offset
                let count = snapshot.events(on: day).count
                Button { offset = index } label: {
                    VStack(spacing: 4) {
                        Text(day.formatted(.dateTime.weekday(.narrow)))
                            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        Text(day.formatted(.dateTime.day()))
                            .font(.body.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Color(uiColor: .systemBackground) : .primary)
                            .frame(width: 36, height: 36)
                            .background { if selected { Circle().fill(Color(uiColor: .label)) } }
                        Circle().fill(Color(uiColor: .secondaryLabel)).frame(width: 4, height: 4).opacity(count == 0 ? 0 : 1)
                    }
                    .dynamicTypeSize(...DynamicTypeSize.xLarge)
                    .frame(maxWidth: .infinity).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(day.formatted(date: .complete, time: .omitted))
                .accessibilityValue(count == 1 ? "1 event" : "\(count) events")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
}

private struct Agenda: View {
    let snapshot: CalendarSnapshot
    let day: Date
    @Binding var offset: Int

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { timeline in
            VStack(alignment: .leading, spacing: 16) {
                schedule(now: timeline.date)
            }
        }
    }

    @ViewBuilder private func schedule(now: Date) -> some View {
        let events = snapshot.events(on: day)
        let earlier = events.filter { $0.end <= now }
        let upcoming = events.filter { $0.end > now }
        if let warning = snapshot.warning {
            Text(warning).font(.callout).foregroundStyle(.secondary)
        } else if let updated = snapshot.updated, !Calendar.current.isDateInToday(updated) {
            Text("Last updated \(updated.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption).foregroundStyle(.secondary)
        } else if upcoming.isEmpty {
            Text(earlier.isEmpty ? "No events scheduled" : "No more events today")
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            if let (index, next) = snapshot.nextEvent(after: day) {
                Button { offset = index } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(next.title).font(.body.weight(.medium)).multilineTextAlignment(.leading)
                            Text("\(next.start.formatted(.dateTime.weekday(.wide))) · \(time(next))")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                    }
                    .padding(14)
                    .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityHint("Show the next scheduled day")
            }
        }
        ForEach(upcoming) { event in row(event, now: now) }
        if !earlier.isEmpty {
            DisclosureGroup("Earlier today") {
                ForEach(earlier) { event in row(event, now: now).padding(.top, 12) }
            }.font(.subheadline).foregroundStyle(.secondary).tint(.secondary)
        }
    }

    private func time(_ event: ScheduleEvent) -> String {
        event.allDay ? "All day" : event.start.formatted(date: .omitted, time: .shortened)
    }

    private func row(_ event: ScheduleEvent, now: Date) -> some View {
        let ongoing = !event.allDay && event.start <= now && event.end > now
        return HStack(spacing: 14) {
            Capsule().fill(ongoing ? Color.accentColor : .secondary.opacity(0.3)).frame(width: 3)
            VStack(alignment: .leading, spacing: 4) {
                Text(event.title).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                Text(duration(event)).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func duration(_ event: ScheduleEvent) -> String {
        if event.allDay { return "All day" }
        if !Calendar.current.isDate(event.start, inSameDayAs: day) {
            return "Until " + event.end.formatted(date: .abbreviated, time: .shortened)
        }
        let sameDay = Calendar.current.isDate(event.end, inSameDayAs: day)
        return time(event) + " – " + event.end.formatted(date: sameDay ? .omitted : .abbreviated, time: .shortened)
    }
}

private struct DayDetails: View {
    @ObservedObject var chat: Chat
    @EnvironmentObject private var notifications: Notifications
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Google Calendar") {
                    if let warning = chat.calendar.warning { Text(warning) }
                    if let date = chat.calendar.updated {
                        LabeledContent("Last updated", value: date.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                Section("Memory") {
                    Text(chat.memoryErrors > 0 ? "Memory paused" : chat.memoryPending > 0 ? "Remembering" : "Memory up to date")
                }
                Section("Reminders") {
                    Button(notifications.status) {
                        if notifications.status.contains("Settings"), let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        } else { notifications.enable() }
                    }
                    AlarmStatusView(alarms: chat.alarms, retry: chat.syncAlarms)
                }
            }
            .navigationTitle("Sync and notifications").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .task { await notifications.refresh() }
        }
    }
}
