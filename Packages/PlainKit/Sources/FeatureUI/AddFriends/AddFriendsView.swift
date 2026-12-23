#if os(iOS)
import BrowserCore
import DesignSystem
import Messages
import Nearby
import PerfSignposts
import SwiftUI

/// Add Friends (docs/research/add-friends-redesign.md §3): the username field, friend requests,
/// People Nearby, the in-person ways and the people asked, on one paper sheet. Each part shows
/// only when it has something; every action answers in its own row.
struct AddFriendsView: View {
    @Bindable var coordinator: PassportCoordinator
    /// The sheet's first screen (Done closes it); pushed from the Passport it has Back.
    var onDone: (() -> Void)?

    @State private var text = ""
    @FocusState private var fieldFocused: Bool
    @State private var linkAnchor = PassportShareAnchor()
    @State private var interval = Signposts.signposter.beginInterval(Signposts.addFriendsOpen)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var model: AddFriendsModel { coordinator.addFriends }
    private var home: PassportHomeModel { coordinator.home }

    var body: some View {
        #if DEBUG
        let _ = SheetDragTrace.body("addFriends")
        #endif
        List {
            if let setup = home.setup {
                setupSection(setup)
            } else {
                searchSection
                requestsSection
                nearbySection
                inPersonSection
                requestedSection
            }
        }
        .listStyle(.insetGrouped)
        .tint(Style.ink)
        .paperList()
        .modifier(AddFriendsTitle(onDone: onDone))
        // Under Reduce Motion the rows take their places at once inside a crossfade, and nothing
        // slides (docs/ui-motion.md §4.4).
        .animation(reduceMotion ? nil : Motion.content, value: model.search)
        .animation(reduceMotion ? nil : Motion.content, value: model.nearbyPeople.map(\.id))
        .animation(reduceMotion ? nil : Motion.content, value: model.requests.map(\.id))
        .crossfadesUnderReduceMotion(
            "\(String(describing: model.search)) \(model.nearbyPeople.map(\.id)) \(model.requests.map(\.id))"
        )
        .onAppear {
            Signposts.signposter.endInterval(Signposts.addFriendsOpen, interval)
            text = model.query
            model.setShown(true)
        }
        .onDisappear { model.setShown(false) }
        .onChange(of: coordinator.found != nil || coordinator.showsScanner) { _, covered in model.setCovered(covered) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in model.setActive(false) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in model.setActive(true) }
        .onChange(of: model.nearbyPeople.map(\.id)) { old, new in
            // VoiceOver hears who arrived, one line per change; focus stays where it is.
            guard UIAccessibility.isVoiceOverRunning else { return }
            let arrived = model.nearbyPeople.filter { !old.contains($0.id) }
            guard !arrived.isEmpty else { return }
            let line = arrived.count == 1 ? String(localized: "\(Self.shownName(arrived[0])) is nearby.") : String(localized: "\(arrived.count) people nearby.")
            UIAccessibility.post(notification: .announcement, argument: line)
        }
        .onChange(of: model.query) { _, query in if query != HandleRules.normalize(text) { text = query } }
        .accessibilityIdentifier("addFriends")
    }

    static func shownName(_ person: NearbySession.Person) -> String {
        AddFriendsWording.name(person.name, handle: person.handle)
    }

    // MARK: Search

    @ViewBuilder private var searchSection: some View {
        Section {
            HStack(spacing: 2) {
                Text("@").foregroundStyle(Style.inkSecondary).accessibilityHidden(true)
                TextField(AddFriendsWording.username, text: $text, prompt: Text(AddFriendsWording.username).foregroundStyle(Style.inkSecondary))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .submitLabel(.search)
                    .focused($fieldFocused)
                    .onSubmit {
                        model.submit()
                        if case .invalid = model.search { fieldFocused = true }
                    }
                    .onChange(of: text) { _, typed in
                        // The field keeps what a username can be: lowercase, no @, no spaces.
                        let normal = String(HandleRules.normalize(typed).prefix(FixedChoices.handleLength.upperBound))
                        if normal != typed { text = normal }
                        model.setQuery(normal)
                    }
                    .accessibilityLabel(AddFriendsWording.username)
                    .accessibilityIdentifier("addFriends.field")
                if !text.isEmpty {
                    Button {
                        text = ""
                        fieldFocused = true
                    } label: {
                        Image(glyph: .dismiss).foregroundStyle(Style.inkSecondary)
                    }
                    .buttonStyle(.plain)
                    .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                    .accessibilityLabel(String(localized: "Clear"))
                    .accessibilityIdentifier("addFriends.clear")
                }
            }
            .frame(minHeight: Metrics.tapTarget)
            .oneLineRow()
            searchResult
        } footer: {
            if case .invalid(let problem) = model.search {
                Text(problem.line).foregroundStyle(Style.inkSecondary).accessibilityIdentifier("addFriends.problem")
            }
        }
        .paperRows()
    }

    @ViewBuilder private var searchResult: some View {
        switch model.search {
        case .empty, .typed, .invalid:
            EmptyView()
        case .checking(let handle):
            if model.isSlow {
                PersonRowLayout(name: "@" + handle, subtitle: AddFriendsWording.checking, avatar: { PassportAvatar(photo: nil, name: handle, size: 40) }) {
                    ProgressView().controlSize(.small)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("addFriends.result")
            }
        case .found(_, let check):
            if check.state == .notReady {
                PersonRowLayout(
                    name: AddFriendsWording.name(check.friend.name, handle: check.friend.handle), subtitle: AddFriendsWording.notReady(check.friend.handle),
                    avatar: { PassportAvatar(photo: nil, name: check.friend.shownName, size: 40, accountID: check.friend.id) }
                ) {
                    RowButton(title: AddFriendsWording.tryAgain, style: .plain) { model.retry() }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("addFriends.result")
            } else {
                PersonRow(friend: check.friend, relation: model.relation(of: check.friend, state: check.state),
                          isSlow: model.slowAdds.contains(check.friend.id.lowercased())) { action in
                    act(action, friend: check.friend, check: check)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("addFriends.result")
            }
        case .own(let handle):
            PersonRowLayout(
                name: coordinator.service.profile.name.isEmpty ? "@" + handle : coordinator.service.profile.name,
                subtitle: AddFriendsWording.thatsYou,
                avatar: { PassportAvatar(photo: coordinator.service.profile.photoJPEG, name: handle, size: 40) }
            ) {
                RowButton(title: AddFriendsWording.showMyCode, style: .plain) { coordinator.showsMyCode = true }
            }
            .accessibilityElement(children: .contain)
                .accessibilityIdentifier("addFriends.result")
        case .notFound(let handle):
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(AddFriendsWording.noAccount(handle)).foregroundStyle(Style.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Button { share() } label: { LinkLabel(title: AddFriendsWording.shareMyLink) }
                    .buttonStyle(.plain)
                    .background { PassportShareAnchorView(anchor: linkAnchor) }
                    .accessibilityIdentifier("addFriends.notFoundShare")
            }
            .padding(.vertical, Spacing.xs)
            .accessibilityElement(children: .contain)
                .accessibilityIdentifier("addFriends.result")
        case .failed(_, let line, let canRetry):
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(line).font(.subheadline).foregroundStyle(Style.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if canRetry {
                    Button { model.retry() } label: { LinkLabel(title: AddFriendsWording.tryAgain) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("addFriends.retry")
                }
            }
            .padding(.vertical, Spacing.xs)
            .accessibilityElement(children: .contain)
                .accessibilityIdentifier("addFriends.result")
        }
    }

    // MARK: Friend requests

    @ViewBuilder private var requestsSection: some View {
        if !model.requests.isEmpty {
            Section {
                ForEach(model.shownRequests) { request in
                    RequestRow(request: request, model: model, coordinator: coordinator)
                }
                if model.hiddenRequestCount > 0 {
                    Button { model.showsAllRequests = true } label: {
                        LinkLabel(title: AddFriendsWording.showAll(model.requests.count))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("addFriends.showAll")
                }
            } header: {
                Text(AddFriendsWording.friendRequests)
            }
            .paperRows()
        }
    }

    // MARK: People Nearby

    @ViewBuilder private var nearbySection: some View {
        if model.nearby != nil, model.nearbyPhase != .unsupported {
            Section {
                if model.nearbyAsks {
                    NearbyAskRow { model.turnOnNearby() }
                } else {
                    nearbyContent
                }
            } header: {
                HStack {
                    Text(AddFriendsWording.nearby)
                    Spacer(minLength: Spacing.s)
                    if !model.nearbyAsks {
                        Menu {
                            Button(AddFriendsWording.turnOff) { model.turnOffNearby() }
                                .accessibilityIdentifier("addFriends.nearbyOff")
                        } label: {
                            Image(glyph: .more)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Style.accent)
                                .frame(minWidth: Metrics.tapTarget, minHeight: 28)
                                .contentShape(.rect)
                        }
                        .accessibilityLabel(AddFriendsWording.more)
                        .accessibilityIdentifier("addFriends.nearbyMenu")
                    }
                }
            } footer: {
                if !model.nearbyAsks, model.nearbyPhase == .looking || model.nearbyPhase == .starting {
                    Text(AddFriendsWording.nearbyVisible).foregroundStyle(Style.inkSecondary)
                        .accessibilityIdentifier("addFriends.nearbyVisible")
                }
            }
            .paperRows()
        }
    }

    @ViewBuilder private var nearbyContent: some View {
        switch model.nearbyPhase {
        case .idle, .starting, .looking, .explaining:
            nearbyPeopleRows
            // The pulse only while nobody is listed: people on screen are the answer.
            if model.nearbyPeople.isEmpty { LookingRow(isQuiet: model.nearbyIsQuiet) }
        case .wifiOff:
            NearbyLineRow(text: AddFriendsWording.wifiOff)
        case .denied:
            // People on the same Wi-Fi still show, matched by the server.
            nearbyPeopleRows
            NearbyLineRow(
                text: model.nearby?.session.onLocalNetwork == true ? AddFriendsWording.localNetworkMore : AddFriendsWording.localNetworkOff,
                button: AddFriendsWording.openSettings
            ) {
                guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                UIApplication.shared.open(url)
            }
        case .unsupported:
            EmptyView()
        case .failed(let failure):
            NearbyLineRow(text: AddFriendsWording.nearbyFailed(failure), button: failure == .other ? AddFriendsWording.tryAgain : nil) {
                model.nearby?.session.retry()
            }
        }
    }

    @ViewBuilder private var nearbyPeopleRows: some View {
        ForEach(model.nearbyPeople) { person in
            let relation = model.relation(nearby: person)
            // A stranger's name, picture and handle show here: Report… and Block on the row's
            // ••• (App Review 1.2). A report sends what the row shows (their username and name)
            // and their messages in the conversation with them, if there is one.
            let friend = Friend(
                id: person.accountID, handle: person.handle, name: person.name.isEmpty ? nil : person.name,
                conversationID: relation.conversationID,
                isBlocked: model.service.blockedAccountIDs.contains { $0.lowercased() == person.accountID.lowercased() }
            )
            PersonRow(
                friend: friend, relation: relation, isSlow: true,
                report: coordinator.onReportPerson.map { report in { report(friend) } },
                block: coordinator.onBlockPerson.map { block in { block(friend) } }
            ) { action in
                guard let nearby = model.nearby else { return }
                switch action {
                case .add, .accept, .retry:
                    Task { await nearby.add(person, coordinator: coordinator) }
                case .message(let conversation):
                    if let conversation { coordinator.open(conversation: conversation) } else { nearby.open(accountID: person.accountID, coordinator: coordinator) }
                case .unblock:
                    break
                }
            }
            .transition(.opacity)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("addFriends.nearbyPerson")
        }
    }

    // MARK: In person

    @ViewBuilder private var inPersonSection: some View {
        Section {
            HStack(spacing: Spacing.m) {
                Tile(title: AddFriendsWording.showMyCode, systemImage: Glyph.myCode.rawValue, id: "addFriends.showCode") { coordinator.showsMyCode = true }
                if PassportCamera.exists {
                    Tile(title: AddFriendsWording.scanCode, systemImage: Glyph.scanCode.rawValue, id: "addFriends.scan") { coordinator.scanTapped() }
                }
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        } header: {
            Text(AddFriendsWording.inPerson)
        }
        Section {
            Button { share() } label: {
                Label {
                    Text(AddFriendsWording.shareMyLink).foregroundStyle(Style.ink)
                } icon: {
                    Image(glyph: .share).foregroundStyle(Style.accent)
                }
                .frame(minHeight: Metrics.tapTarget)
            }
            .oneLineRow()
            .background { PassportShareAnchorView(anchor: linkAnchor) }
            .accessibilityIdentifier("addFriends.shareLink")
        }
        .paperRows()
    }

    private func share() {
        guard let link = home.myLink else { return }
        model.setCovered(true, by: "share")
        linkAnchor.share(link, title: "@" + (home.handle ?? ""), kind: "link") { [model] _ in model.setCovered(false, by: "share") }
    }

    // MARK: Requested

    @ViewBuilder private var requestedSection: some View {
        let asked = model.outgoing
        if !asked.isEmpty {
            Section {
                ForEach(asked) { request in
                    PersonRowLayout(
                        name: AddFriendsWording.name(request.from.name, handle: request.from.handle),
                        subtitle: AddFriendsWording.askedLine(request.from.handle, at: request.receivedAt),
                        avatar: { PassportAvatar(photo: nil, name: request.from.shownName, size: 40, accountID: request.from.id) }
                    ) {
                        RowButton(title: AddFriendsWording.message, style: .plain) { coordinator.open(conversation: request.id) }
                            .accessibilityLabel(AddFriendsWording.messageLabel(request.from.shownName))
                    }
                    .accessibilityElement(children: .contain)
                .accessibilityIdentifier("addFriends.requested")
                }
            } header: {
                Text(AddFriendsWording.requestedSection)
            }
            .paperRows()
        }
    }

    // MARK: Setup

    @ViewBuilder private func setupSection(_ setup: ChatSetup) -> some View {
        Section {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(MessagesWording.setupTitle(setup)).foregroundStyle(Style.ink)
                if let detail = MessagesWording.setupDetail(setup) {
                    Text(detail).font(.footnote).foregroundStyle(Style.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, Spacing.xs)
            .accessibilityElement(children: .combine)
            if setup != .publishing {
                Button { coordinator.root = .home } label: { LinkLabel(title: MessagesWording.setupOptions) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("addFriends.setupPassport")
            }
        }
        .paperRows()
    }

    // MARK: Actions

    private func openChat(_ check: PassportCheck) {
        let deliver = coordinator.prepareConversationDelivery()
        Task {
            if let conversation = await model.openChat(check) { coordinator.open(conversation: conversation, deliver: deliver) }
        }
    }

    private func act(_ action: PersonRow.Action, friend: Friend, check: PassportCheck?) {
        switch action {
        case .add, .retry:
            guard let check else { return }
            if action == .retry, model.isChatFailed(friend) { return openChat(check) }
            Task { await model.add(check) }
        case .accept:
            if case .wantsYou(let request) = model.relation(of: friend, state: check?.state) {
                Task { await model.accept(request) }
            }
        case .message(let conversation):
            if let conversation { return coordinator.open(conversation: conversation) }
            // A changed identity is the conversation's to accept: never through an add.
            guard let check, check.state != .identityChanged else { return }
            openChat(check)
        case .unblock:
            Task {
                try? await coordinator.service.unblock(accountID: friend.id)
                model.retry()
            }
        }
    }
}

/// The header: Done on the sheet's first screen, Back when pushed from the Passport.
private struct AddFriendsTitle: ViewModifier {
    var onDone: (() -> Void)?

    func body(content: Content) -> some View {
        if let onDone {
            content.sheetTitle(AddFriendsWording.title, onDone: onDone)
        } else {
            content.sheetTitle(AddFriendsWording.title)
        }
    }
}

// MARK: - Rows

/// A person: picture, name, a line under it, and one control. At the accessibility sizes the
/// control goes under the name.
struct PersonRowLayout<Avatar: View, Control: View>: View {
    var name: String
    var subtitle: String?
    @ViewBuilder var avatar: () -> Avatar
    @ViewBuilder var control: () -> Control
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.s)) : AnyLayout(HStackLayout(spacing: Spacing.m))
        layout {
            HStack(spacing: Spacing.m) {
                avatar()
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).foregroundStyle(Style.ink).lineLimit(stacked ? nil : 3)
                    if let subtitle {
                        Text(subtitle).font(.footnote).foregroundStyle(Style.inkSecondary).lineLimit(stacked ? nil : 2)
                            .contentTransition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // The hairline starts under the name, not under the picture.
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            }
            .accessibilityElement(children: .combine)
            control()
                .padding(.leading, stacked ? 40 + Spacing.m : 0)
        }
        .padding(.vertical, 2)
    }
}

private extension View {
    /// A row of one line whose content is a 44 pt target: 52 pt, as the app's other rows. The
    /// list's own insets around the target made it 66.
    func oneLineRow() -> some View { listRowInsets(.vertical, Spacing.xs) }
}

/// A row's button: the filled pill for the step that starts something (Add, Accept), plain accent
/// text for the ones that go somewhere (Message, Try Again).
struct RowButton: View {
    enum Look { case filled, plain }
    var title: String
    var style: Look
    var isBusy = false
    var identifier: String?
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Text(title).opacity(isBusy ? 0 : 1)
                if isBusy { ProgressView().controlSize(.small).tint(style == .filled ? .white : Style.accent) }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(style == .filled ? Color.white : Style.accent)
            .padding(.horizontal, style == .filled ? 14 : 4)
            .padding(.vertical, 7)
            .background {
                if style == .filled { Capsule().fill(Color(uiColor: Palette.accentFill)) }
            }
            .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .contentTransition(.opacity)
        .animation(Motion.quick, value: title)
        .modifier(RowButtonIdentifier(identifier: identifier))
    }
}

/// A row button's identifier, only when it has one (an empty one would hide the caller's).
private struct RowButtonIdentifier: ViewModifier {
    var identifier: String?

    func body(content: Content) -> some View {
        if let identifier { content.accessibilityIdentifier(identifier) } else { content }
    }
}

/// Someone found, nearby or scanned, with the button for where the user stands with them.
struct PersonRow: View {
    enum Action: Equatable {
        case add, accept, retry, unblock
        case message(String?)
    }

    var friend: Friend
    var relation: AddFriendsModel.Relation
    var isSlow = false
    /// Report… and Block on the row's ••• (People Nearby): nil leaves each out.
    var report: (() -> Void)?
    var block: (() -> Void)?
    var act: (Action) -> Void

    var body: some View {
        PersonRowLayout(name: AddFriendsWording.name(friend.name, handle: friend.handle), subtitle: subtitle, avatar: {
            PassportAvatar(photo: nil, name: friend.shownName, size: 40, accountID: friend.id)
        }) {
            HStack(spacing: Spacing.xs) {
                control
                safetyMenu
            }
        }
        // The row's change in place (Add to Requested, Accept to Message): its button and line
        // crossfade, quick, so the row never jumps (docs/ui-motion.md, Motion.quick).
        .animation(Motion.orCrossfade(Motion.quick), value: stateKey)
    }

    /// Which control and line show, for the crossfade between them.
    private var stateKey: String {
        switch relation {
        case .none: "none"
        case .adding: "adding"
        case .requested: "requested"
        case .wantsYou: "wantsYou"
        case .friends: "friends"
        case .blocked: "blocked"
        case .failed(let line): "failed:\(line)"
        }
    }

    private var subtitle: String? {
        switch relation {
        case .requested: AddFriendsWording.line(friend.name, handle: friend.handle, state: AddFriendsWording.requested)
        case .friends: AddFriendsWording.line(friend.name, handle: friend.handle, state: AddFriendsWording.friends)
        case .blocked: AddFriendsWording.blocked(friend.handle)
        case .failed(let line): line
        default: AddFriendsWording.line(friend.name, handle: friend.handle)
        }
    }

    /// Report… and Block, as a request's ••• has them. Gone once blocked.
    @ViewBuilder private var safetyMenu: some View {
        if report != nil || block != nil, relation != .blocked, !friend.isBlocked {
            Menu {
                if let report {
                    Button { report() } label: { Label(AddFriendsWording.report, glyph: .report) }
                        .accessibilityIdentifier("addFriends.personReport")
                }
                if let block {
                    Button(role: .destructive) { block() } label: { Label(AddFriendsWording.block(friend.handle), glyph: .block) }
                        .accessibilityIdentifier("addFriends.personBlock")
                }
            } label: {
                Image(glyph: .more)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Style.inkSecondary)
                    .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                    .contentShape(.rect)
            }
            .accessibilityLabel(AddFriendsWording.more)
            .accessibilityIdentifier("addFriends.personMore")
        }
    }

    @ViewBuilder private var control: some View {
        switch relation {
        case .none:
            RowButton(title: AddFriendsWording.add, style: .filled, identifier: "addFriends.add.\(friend.handle)") { act(.add) }
                .accessibilityLabel(AddFriendsWording.addLabel(AddFriendsWording.name(friend.name, handle: friend.handle)))
        case .adding:
            RowButton(title: AddFriendsWording.add, style: .filled, isBusy: isSlow) {}
                .disabled(true)
                .accessibilityLabel(AddFriendsWording.addLabel(AddFriendsWording.name(friend.name, handle: friend.handle)))
        case .requested(let conversation), .friends(let conversation):
            RowButton(title: AddFriendsWording.message, style: .plain, identifier: "addFriends.message.\(friend.handle)") { act(.message(conversation)) }
                .accessibilityLabel(AddFriendsWording.messageLabel(AddFriendsWording.name(friend.name, handle: friend.handle)))
        case .wantsYou:
            RowButton(title: AddFriendsWording.accept, style: .filled, identifier: "addFriends.accept.\(friend.handle)") { act(.accept) }
                .accessibilityLabel(AddFriendsWording.acceptLabel(AddFriendsWording.name(friend.name, handle: friend.handle)))
        case .blocked:
            RowButton(title: AddFriendsWording.unblock, style: .plain) { act(.unblock) }
        case .failed:
            RowButton(title: AddFriendsWording.tryAgain, style: .plain) { act(.retry) }
                .accessibilityIdentifier("addFriends.retry.\(friend.handle)")
        }
    }
}

/// A request's link card: the picture at its shape (decoded off the main thread; the blurred
/// stand-in until then), the title and the site. Not a link: a request's page opens after the
/// accept, from the conversation.
private struct RequestCardPreview: View {
    var card: MessageCard
    @State private var picture: UIImage?
    @State private var width: CGFloat = 0

    private var aspect: Double? {
        card.imageUnavailable ? nil : card.imageAspect.map { min(max($0, ChatCardLayout.aspects.lowerBound), ChatCardLayout.aspects.upperBound) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let aspect {
                // The card's full width; a tall picture is cropped to the height limit.
                Color(uiColor: Palette.paperHairline)
                    .frame(maxWidth: .infinity)
                    .frame(height: min(width / aspect, FixedChoices.messagesRequestCardPictureMaxHeight).rounded())
                    .overlay {
                        if let picture {
                            Image(uiImage: picture).resizable().scaledToFill().transition(.opacity)
                        }
                    }
                    .clipped()
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                if let title = card.title ?? card.caption, !title.isEmpty {
                    Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Style.ink).lineLimit(2)
                }
                Text(ChatCardLayout.addressText(card.url)).font(.footnote).foregroundStyle(Style.inkSecondary).lineLimit(1)
            }
            .padding(Spacing.s)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Style.card)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Style.hairline, lineWidth: 1))
        .task(id: card.imageFile ?? URL(fileURLWithPath: "/")) {
            let file = card.imageFile, thumb = card.imageThumb
            let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                if let file { return ChatPictures.decode(.file(file)) }
                return thumb.flatMap { ChatPictures.decodeSmall($0) }
            }.value
            withAnimation(Motion.orCrossfade(Motion.content)) { picture = image }
        }
    }
}

/// One friend request: who, their one message (two lines; a tap shows it whole, nothing is marked
/// read), Accept or Join, and the visible ••• with Delete, Report and Block.
private struct RequestRow: View {
    var request: FriendRequest
    var model: AddFriendsModel
    var coordinator: PassportCoordinator
    @State private var isExpanded = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var who: String { AddFriendsWording.name(request.from.name, handle: request.from.handle) }
    private var title: String { request.isGroup ? AddFriendsWording.invited(who, to: request.groupTitle) : who }
    private var isAccepted: Bool { model.isAccepted(request) }
    private var work: PassportHomeModel.RequestAction? { model.home.requestWork[request.id] }

    private var subtitle: String? {
        guard isAccepted else { return AddFriendsWording.line(request.from.name, handle: request.from.handle) }
        return AddFriendsWording.line(request.from.name, handle: request.from.handle, state: request.isGroup ? AddFriendsWording.joined : AddFriendsWording.friends)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            PersonRowLayout(name: title, subtitle: subtitle, avatar: {
                PassportAvatar(photo: nil, name: who, size: 40, accountID: request.from.id)
            }) {
                HStack(spacing: Spacing.xs) {
                    if isAccepted {
                        RowButton(title: request.isGroup ? AddFriendsWording.open : AddFriendsWording.message, style: .plain) {
                            coordinator.open(conversation: request.id)
                        }
                        .accessibilityIdentifier("addFriends.requestOpen")
                    } else {
                        RowButton(title: request.isGroup ? AddFriendsWording.join : AddFriendsWording.accept, style: .filled, isBusy: work == .accept) {
                            Task { await model.accept(request) }
                        }
                        .disabled(work != nil)
                        .accessibilityLabel(request.isGroup ? AddFriendsWording.joinLabel(who) : AddFriendsWording.acceptLabel(who))
                        .accessibilityIdentifier("addFriends.requestAccept")
                        menu
                    }
                }
            }
            if let card = request.card, !isAccepted {
                // A link's card: its words, then the card with its picture (owner, 2026-12-07).
                // Between them, what shows between the name and the words: the room the buttons'
                // height leaves under the name.
                VStack(alignment: .leading, spacing: Spacing.l) {
                    if let text = request.text, !text.isEmpty {
                        Text(text).font(.subheadline).foregroundStyle(Style.inkSecondary)
                            .lineLimit(isExpanded || typeSize.isAccessibilitySize ? nil : 2)
                    }
                    RequestCardPreview(card: card)
                }
                .padding(.leading, 40 + Spacing.m)
                .contentShape(.rect)
                .onTapGesture { withAnimation(Motion.orCrossfade(Motion.content)) { isExpanded.toggle() } }
                .transition(.asymmetric(insertion: .opacity, removal: .opacity.animation(.linear(duration: Motion.stepFadeOut))))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("addFriends.requestCard")
            } else if let preview = request.preview, !preview.isEmpty, !isAccepted {
                Text(preview)
                    .font(.subheadline)
                    .foregroundStyle(Style.inkSecondary)
                    .lineLimit(isExpanded || typeSize.isAccessibilitySize ? nil : 2)
                    .padding(.leading, 40 + Spacing.m)
                    .contentShape(.rect)
                    .onTapGesture { withAnimation(Motion.orCrossfade(Motion.content)) { isExpanded.toggle() } }
                    // Accepted: the words go first, then the room closes, so the line is never
                    // cut by the row's edge on its way out (design review, 2026-12-07).
                    .transition(.asymmetric(insertion: .opacity, removal: .opacity.animation(.linear(duration: Motion.stepFadeOut))))
                    .accessibilityIdentifier("addFriends.requestPreview")
            }
            if let line = model.home.requestFailures[request.id] {
                Text(line).font(.footnote).foregroundStyle(Style.inkSecondary)
                    .padding(.leading, 40 + Spacing.m)
                    .accessibilityIdentifier("addFriends.requestFailure")
            }
        }
        // Accept in place: Message replaces the button and the message folds away, as one
        // content change (docs/ui-motion.md, Motion.content).
        .animation(Motion.orCrossfade(Motion.content), value: isAccepted)
        .accessibilityElement(children: .contain)
                .accessibilityIdentifier("addFriends.request")
    }

    private var menu: some View {
        Menu {
            Button(role: .destructive) { Task { await model.delete(request) } } label: {
                Label(AddFriendsWording.delete, glyph: .delete)
            }
            .accessibilityIdentifier("addFriends.requestDelete")
            if let report = coordinator.onReportRequest {
                Button { report(request) } label: { Label(AddFriendsWording.report, glyph: .report) }
                    .accessibilityIdentifier("addFriends.requestReport")
            }
            if let block = coordinator.onBlockRequest {
                Button(role: .destructive) { block(request) } label: {
                    Label(AddFriendsWording.block(request.from.handle), glyph: .block)
                }
                .accessibilityIdentifier("addFriends.requestBlock")
            }
        } label: {
            Image(glyph: .more)
                .font(.body.weight(.semibold))
                .foregroundStyle(Style.inkSecondary)
                .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                .contentShape(.rect)
        }
        .disabled(work != nil)
        .accessibilityLabel(AddFriendsWording.more)
        .accessibilityIdentifier("addFriends.requestMore")
    }
}

/// People Nearby's first-time row: what it does, that it goes both ways, and Turn On.
private struct NearbyAskRow: View {
    var turnOn: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.s)) : AnyLayout(HStackLayout(spacing: Spacing.m))
        layout {
            HStack(spacing: Spacing.m) {
                Image(glyph: .nearby)
                    .font(.title3)
                    .foregroundStyle(Style.accent)
                    .frame(width: 40)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(AddFriendsWording.nearbyAsk).foregroundStyle(Style.ink)
                    Text(AddFriendsWording.nearbyAskDetail).font(.footnote).foregroundStyle(Style.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            RowButton(title: AddFriendsWording.turnOn, style: .filled, action: turnOn)
                .padding(.leading, stacked ? 40 + Spacing.m : 0)
                .accessibilityIdentifier("addFriends.nearbyOn")
        }
        .padding(.vertical, Spacing.xs)
        .accessibilityElement(children: .contain)
                .accessibilityIdentifier("addFriends.nearbyAsk")
    }
}

/// "Looking…" while nobody is listed: the radio's pulse shows the search without words changing.
/// Quiet (a while with nobody): what to try, in words only, and the pulse stops.
private struct LookingRow: View {
    var isQuiet: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: Spacing.m) {
            if !isQuiet {
                Image(glyph: .looking)
                    .foregroundStyle(Style.accent)
                    .symbolEffect(.variableColor.iterative, options: .repeating, isActive: !reduceMotion)
                    .frame(width: 40)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(isQuiet ? AddFriendsWording.nobodyYet : AddFriendsWording.looking).foregroundStyle(Style.inkSecondary)
                if isQuiet {
                    Text(AddFriendsWording.lookingHint).font(.footnote).foregroundStyle(Style.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, Spacing.xs)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("addFriends.looking")
    }
}

/// One line, with at most one button under it.
private struct NearbyLineRow: View {
    var text: String
    var button: String?
    var action: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(text).font(.subheadline).foregroundStyle(Style.inkSecondary).fixedSize(horizontal: false, vertical: true)
            if let button {
                Button(action: action) { LinkLabel(title: button) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("addFriends.nearbyLineButton")
            }
        }
        .padding(.vertical, Spacing.xs)
        .accessibilityIdentifier("addFriends.nearbyLine")
    }
}

/// A text button's label with its whole 44-point height tappable.
private struct LinkLabel: View {
    var title: String

    var body: some View {
        Text(title)
            .fontWeight(.semibold)
            .foregroundStyle(Style.accent)
            .frame(minHeight: Metrics.tapTarget)
            .contentShape(.rect)
    }
}

/// A captioned tile, in the page sheet's tile style: a lifted card, the symbol over its word.
private struct Tile: View {
    var title: String
    var systemImage: String
    var id: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: Spacing.s) {
                Image(systemName: systemImage).font(.title).foregroundStyle(Style.accent)
                    .accessibilityHidden(true)
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(Style.ink).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 84)
            .padding(.vertical, Spacing.s)
            .background(Style.card, in: .rect(cornerRadius: 16, style: .continuous))
            .contentShape(.rect(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}
#endif
