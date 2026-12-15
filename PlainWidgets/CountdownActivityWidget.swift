import ActivityKit
import AppIntents
import PlainShared
import SwiftUI
import WidgetKit

// A countdown on the Lock Screen and in the Dynamic Island (docs/research/chat-timer-plan.md §5.2):
// the label and the sender from the app's App Group record (never from a push), a ring and the
// time that count by themselves (no push while counting), "Now" once Plain or the server says
// zero passed, and In / Late / Can't for a recipient while it runs.

struct CountdownActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CountdownActivityAttributes.self) { context in
            let record = CountdownActivityRecords.record(context.attributes.c, accountTag: context.attributes.a)
            CountdownLockView(record: record, accountTag: context.attributes.a, state: context.state)
                .padding(16)
                .activityBackgroundTint(nil)
                .widgetURL(Self.tapURL(for: record))
        } dynamicIsland: { context in
            let record = CountdownActivityRecords.record(context.attributes.c, accountTag: context.attributes.a)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    CountdownRing(record: record, state: context.state).frame(width: 36, height: 36)
                }
                DynamicIslandExpandedRegion(.center) {
                    CountdownTitle(record: record)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    CountdownTime(record: record, state: context.state).font(.title3.monospacedDigit().weight(.semibold))
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if let record, record.canAnswer, context.state.z != 1 {
                        CountdownButtons(record: record, accountTag: context.attributes.a)
                    }
                }
            } compactLeading: {
                CountdownRing(record: record, state: context.state).frame(width: 18, height: 18)
            } compactTrailing: {
                CountdownTime(record: record, state: context.state).font(.caption.monospacedDigit().weight(.semibold)).frame(maxWidth: 52)
            } minimal: {
                CountdownRing(record: record, state: context.state).frame(width: 18, height: 18)
            }
            .widgetURL(Self.tapURL(for: record))
            .keylineTint(.primary)
        }
    }

    private static func tapURL(for record: CountdownActivityRecord?) -> URL {
        guard let record else { return PlainLink.url(for: .openMessages) }
        return PlainLink.url(for: .openChat(conversationID: record.conversationID, messageID: record.messageID))
    }
}

private struct CountdownLockView: View {
    let record: CountdownActivityRecord?
    let accountTag: String?
    let state: CountdownActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                CountdownRing(record: record, state: state).frame(width: 40, height: 40)
                CountdownTitle(record: record)
                Spacer(minLength: 8)
                CountdownTime(record: record, state: state).font(.title2.monospacedDigit().weight(.semibold))
            }
            if let record, record.canAnswer, state.z != 1 {
                CountdownButtons(record: record, accountTag: accountTag)
            }
        }
    }
}

private struct CountdownTitle: View {
    let record: CountdownActivityRecord?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(record?.cardLabel ?? String(localized: "Countdown")).font(.headline).lineLimit(2)
            if let sender = record?.sender { Text(sender).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
        }
    }
}

/// The time left, counted by the system; "Now" from zero (when Plain or the server said so, or
/// once the wall-clock end passed at a redraw). Converts server-time `e` using `record?.offset`
/// (§13.4); never reads `w`.
private struct CountdownTime: View {
    let record: CountdownActivityRecord?
    let state: CountdownActivityAttributes.ContentState

    var body: some View {
        let now = Date()
        let end = state.wallEnd(for: record)
        if state.z == 1 || end <= now {
            Text(String(localized: "Now"))
        } else {
            Text(timerInterval: now...end, countsDown: true).multilineTextAlignment(.trailing)
        }
    }
}

/// The ring: the share of the span gone, drawn by the system as time passes. Converts server-time
/// `e` using `record?.offset` (§13.4); never reads `w`.
private struct CountdownRing: View {
    let record: CountdownActivityRecord?
    let state: CountdownActivityAttributes.ContentState

    var body: some View {
        let end = state.wallEnd(for: record)
        let start = record.map { Date(timeIntervalSince1970: $0.start) } ?? end.addingTimeInterval(-600)
        if state.z == 1 || end <= Date() || start >= end {
            Circle().stroke(lineWidth: 3)
        } else {
            ProgressView(timerInterval: start...end, countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }
                .progressViewStyle(.circular)
        }
    }
}

private struct CountdownButtons: View {
    let record: CountdownActivityRecord
    let accountTag: String?

    var body: some View {
        HStack(spacing: 8) {
            button("in", String(localized: "In"))
            button("late", String(localized: "Late"))
            button("out", String(localized: "Can't"))
        }
    }

    private func button(_ answer: String, _ title: String) -> some View {
        Button(intent: CountdownAnswerIntent(key: record.key, answer: answer, accountTag: accountTag)) {
            Text(title).font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.bordered)
        .tint(record.answer == answer ? .accentColor : .secondary)
        .accessibilityLabel(answer == "in" ? String(localized: "I'm In") : title)
    }
}
