#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

/// A group's faces under a message (group-seen; docs/research/group-seen.md): the people who
/// have read up to here, a small face each, "+N" past four. A tap, or a long press, lists them
/// all by name in a menu on the faces themselves (docs/ui-reference.md, "Options live on the
/// object"). VoiceOver hears every name with the message (`ChatMessageCell`), so the strip
/// itself is not an element.
final class ChatSeenFacesView: UIButton {
    private var faces: [(id: UUID, view: ChatAvatarView)] = []
    private let more = UILabel()
    /// The people with a face in the strip, in order.
    private(set) var people: [ChatPerson] = []
    /// Everyone who has read up to here, for the list: under a countdown, those whose answer face
    /// shows have no face here but are still listed (fix-seen-face-twice).
    private(set) var listed: [ChatPerson] = []
    /// Faces left out while a moving copy glides to their place (`ConversationViewController`).
    private var waiting: Set<UUID> = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        showsMenuAsPrimaryAction = true
        more.textColor = Palette.inkSecondary
        more.isUserInteractionEnabled = false
        addSubview(more)
        isAccessibilityElement = false
        accessibilityIdentifier = "chat.seen"
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: ChatSeenFacesView, _) in
            view.colorEdges()
        }
        menu = UIMenu(title: MessagesWording.seenByTitle, children: [
            UIDeferredMenuElement.uncached { [weak self] done in done(self?.menuItems() ?? []) },
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// `people`: the faces' people, in order; `listing`: everyone the list names; `faces`: each
    /// shown face's frame in this view; `more`: where "+N" goes.
    func show(_ people: [ChatPerson], listing: [ChatPerson], faces frames: [CGRect], more moreFrame: CGRect?, moreText: String?, font: UIFont) {
        self.people = people
        listed = listing
        let shown = Array(people.prefix(frames.count))
        var kept = faces
        faces = []
        for (index, person) in shown.enumerated() {
            let view: ChatAvatarView
            if let i = kept.firstIndex(where: { $0.id == person.id }) {
                view = kept.remove(at: i).view
            } else if !kept.isEmpty {
                view = kept.removeLast().view
            } else {
                view = ChatAvatarView()
                view.isUserInteractionEnabled = false
                view.layer.borderWidth = 1.5
                insertSubview(view, at: 0)
            }
            view.frame = frames[index]
            view.show(person)
            view.layoutIfNeeded()
            // The first is in front, as the typing bubble's faces are.
            view.layer.zPosition = CGFloat(-index)
            view.isHidden = waiting.contains(person.id)
            view.alpha = 1
            faces.append((person.id, view))
        }
        for spare in kept { spare.view.removeFromSuperview() }
        more.isHidden = moreText == nil
        more.text = moreText
        more.font = font
        more.frame = moreFrame ?? .zero
        colorEdges()
    }

    /// A face's frame in this view, while it shows here.
    func faceFrame(of person: UUID) -> CGRect? {
        faces.first { $0.id == person }?.view.frame
    }

    /// Leaves a face out until `release` (a copy is gliding to it).
    func hold(_ person: UUID) {
        waiting.insert(person)
        faces.first { $0.id == person }?.view.isHidden = true
    }

    func release(_ person: UUID) {
        waiting.remove(person)
        faces.first { $0.id == person }?.view.isHidden = false
    }

    func releaseAll() {
        waiting = []
        for face in faces { face.view.isHidden = false }
    }

    /// Nothing here: hidden, with nobody to list or to wait for (a reused row).
    func clear() {
        releaseAll()
        people = []
        listed = []
        isHidden = true
    }

    /// Faces that arrive with no place before (someone's first read here): they fade in.
    func prepareArrivals(_ ids: Set<UUID>) {
        for face in faces where ids.contains(face.id) { face.view.alpha = 0 }
    }

    func settleArrivals() {
        for face in faces { face.view.alpha = 1 }
    }

    /// Faces sit on the paper, with a ring of it between overlapping ones.
    private func colorEdges() {
        let paper = Palette.background.resolvedColor(with: traitCollection).cgColor
        for face in faces { face.view.layer.borderColor = paper }
    }

    // MARK: The list

    /// Everyone here, by name, with their face. Choosing one does nothing more: the list says
    /// who, as Instagram's does.
    private func menuItems() -> [UIMenuElement] {
        listed.map { person in
            UIAction(title: person.name, subtitle: person.handleLine, image: Self.menuFace(person, traits: traitCollection)) { _ in }
        }
    }

    /// A person's face for the menu: the photo when it is decoded already, else the initial on
    /// their wash, drawn the way the strip draws it.
    private static func menuFace(_ person: ChatPerson, traits: UITraitCollection) -> UIImage {
        let side: CGFloat = 28
        let view = ChatAvatarView(frame: CGRect(x: 0, y: 0, width: side, height: side))
        view.overrideUserInterfaceStyle = traits.userInterfaceStyle
        view.show(person)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat(for: traits)
        return UIGraphicsImageRenderer(size: view.bounds.size, format: format).image { context in
            view.layer.render(in: context.cgContext)
        }.withRenderingMode(.alwaysOriginal)
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        Signposts.signposter.emitEvent(Signposts.messagesSeenList, "\(self.listed.count)")
        // The list gets the screen, never the keys over it (design round: on the Duo's outer
        // screen a field took the keyboard back under the menu). Every window of the scene, now
        // and once the menu has landed.
        let lower = { [weak self] in
            for window in self?.window?.windowScene?.windows ?? [] { window.endEditing(true) }
        }
        lower()
        animator?.addCompletion(lower)
    }

    /// A small strip, a full-size target: the touch area grows to 44 pt around it (inside its
    /// row; docs/ui-reference.md, "Tap targets are at least 44 pt").
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let dx = min(0, (bounds.width - 44) / 2), dy = min(0, (bounds.height - 44) / 2)
        return bounds.insetBy(dx: dx, dy: dy).contains(point)
    }
}
#endif
