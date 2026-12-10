#if os(iOS)
import BrowserCore
import DesignSystem
import SwiftUI

// The Turn On card (docs/research/notification-permission.md): right after a sign-up's print or
// a sign-in, while iOS has never asked. A notification as Plain's will arrive, the one line of
// what it gives, Turn On (then iOS's question) and Not Now. The sheet shows it as its page; the
// intro's Messages step shows the banner in its picture's place and the buttons in the form's.

/// The words, one place for the sheet and the intro.
enum PassportNotificationsWords {
    static let title = String(localized: "Notifications")
    static let benefit = String(localized: "Know when friends message you.")
}

/// A friend's message as Plain's notification shows it (a communication notification: the
/// sender's picture with Plain's mark on it, the name, the words). It drops in a moment after the
/// card shows. Decorative: VoiceOver reads the benefit line instead.
struct NotificationPreviewBanner: View {
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .subheadline) private var avatar: CGFloat = 38

    var body: some View {
        HStack(alignment: .center, spacing: Spacing.m) {
            PassportAvatar(photo: nil, name: "Ana", size: avatar, accountID: "preview.ana")
                .overlay(alignment: .bottomTrailing) {
                    // Plain's icon on the sender's picture, as iOS draws a message notification.
                    StemMark(shadowed: false, icon: AppIcons.current)
                        .frame(width: avatar * 0.3 * MarkGeometry.aspect, height: avatar * 0.3)
                        .frame(width: avatar * 0.46, height: avatar * 0.46)
                        .background(Color(uiColor: IntroPaper.sheet), in: .rect(cornerRadius: avatar * 0.12, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: avatar * 0.12, style: .continuous).strokeBorder(Style.hairline, lineWidth: 1)
                        }
                        .offset(x: avatar * 0.14, y: avatar * 0.14)
                }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: "Ana").font(.subheadline.weight(.semibold)).foregroundStyle(Style.ink)
                    Spacer(minLength: Spacing.s)
                    Text("now").font(.footnote).foregroundStyle(Style.inkSecondary)
                }
                Text("Dinner tonight?").font(.subheadline).foregroundStyle(Style.ink)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.m)
        .frame(maxWidth: 340)
        .background {
            let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
            shape.fill(Style.card.shadow(.drop(color: Color(uiColor: Palette.floatingShadow).opacity(0.1), radius: 8, y: 3)))
                .overlay { shape.strokeBorder(Style.hairline, lineWidth: 1) }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .opacity(shown ? 1 : 0)
        .offset(y: shown || reduceMotion ? 0 : -18)
        .accessibilityHidden(true)
        .accessibilityIdentifier("notificationsPreview")
        .task {
            guard !shown else { return }
            try? await Task.sleep(for: .seconds(FixedChoices.notificationsBannerDelay))
            // Content arriving: no bounce, nothing threw it (docs/ui-motion.md §3).
            withAnimation(reduceMotion ? IntroMotion.crossfade : Motion.content) { shown = true }
        }
    }
}

/// Turn On, then iOS's question; Not Now, never asked again on a timer. The intro's Not Now look.
struct PassportNotificationsButtons: View {
    var flow: PassportFlow
    var place: PassportFormPlace

    var body: some View {
        VStack(spacing: Spacing.s) {
            Button { Task { await flow.turnOnNotifications() } } label: {
                PassportButtonLabel(title: String(localized: "Turn On"), isBusy: flow.isAskingNotifications)
            }
            .passportMainButton()
            .accessibilityHint(Text(PassportNotificationsWords.benefit))
            .accessibilityIdentifier(place.isIntro ? "introNotificationsTurnOn" : "passportNotificationsTurnOn")
            Button { flow.notificationsNotNow() } label: {
                Text("Not Now")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Style.ink.opacity(0.7))
                    .frame(maxWidth: .infinity, minHeight: MessagesButtons.height)
                    .contentShape(.rect)
            }
            .accessibilityIdentifier(place.isIntro ? "introNotificationsNotNow" : "passportNotificationsNotNow")
        }
        .disabled(flow.isAskingNotifications)
    }
}

/// The sheet's page: the banner, the heading and its line, the buttons low in one hand's reach.
struct PassportNotificationsPage: View {
    var flow: PassportFlow

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: Spacing.xl)
                    NotificationPreviewBanner()
                    VStack(spacing: Spacing.s) {
                        Text(PassportNotificationsWords.title)
                            .font(.system(.largeTitle, design: .serif).weight(.semibold))
                            .foregroundStyle(Style.ink)
                            .accessibilityAddTraits(.isHeader)
                        Text(PassportNotificationsWords.benefit)
                            .font(.subheadline)
                            .foregroundStyle(Style.inkSecondary)
                    }
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Spacing.xl)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("passportNotificationsHeading")
                    Spacer(minLength: Spacing.xl)
                    PassportNotificationsButtons(flow: flow, place: .sheet)
                        .padding(.bottom, Spacing.m)
                }
                .padding(.horizontal, Spacing.xl)
                .passportColumn()
                .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .top)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .paperSheet()
        // No Done beside Not Now (design round): Not Now is the way on, and a swipe down still
        // closes the sheet without counting an answer.
        .sheetTitle("") { EmptyView() } trailing: {
            if flow.hasMusic { MusicToggle(on: .paper) }
        }
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 12)))
        .accessibilityIdentifier("passportNotifications")
    }
}
#endif
