#if os(iOS)
import DesignSystem
import os
import PerfSignposts
import UIKit

/// A group's faces moving as people read on (group-seen; docs/research/group-seen.md,
/// docs/ui-motion.md §3): a face that changes message glides from where it stood to its new
/// place on `Motion.content`, with the rows making and closing its room; one that arrives from
/// nowhere on screen fades in where it lands, one that leaves fades out where it was. Under
/// Reduce Motion the history crossfades instead (`apply`'s settle path), and nothing glides.
/// Everything here comes from the measured rows, never from a cell's views.
extension ConversationViewController {
    /// Where a face stands: its person, its message and its frame in the collection view's content.
    struct SeenFace {
        var person: ChatPerson
        var message: UUID
        var frame: CGRect
        /// The top of its row then: a face that leaves rides with its row to where it is now.
        var rowTop: CGFloat
    }

    /// The people under a row, in order: what tells a moved face from a kept one.
    nonisolated static func seenIDs(_ row: ChatRowLayout) -> [UUID] {
        guard !row.seenFaces.isEmpty || row.seenMoreText != nil, case .bubble = row.row else { return [] }
        return row.seenPeople.map(\.id)
    }

    /// The shown faces of `rows` (as the layout places them now) within a screen of the view.
    func seenFaces(_ rows: [ChatRowLayout]) -> [UUID: SeenFace] {
        let area = collectionView.bounds.insetBy(dx: 0, dy: -collectionView.bounds.height)
        let rtl = collectionView.effectiveUserInterfaceLayoutDirection == .rightToLeft
        var faces: [UUID: SeenFace] = [:]
        // Only the rows within that area (a binary search for the first): a long history costs
        // what is on screen.
        var index = layout.firstIndex(below: area.minY) ?? rows.count
        while index < rows.count, let frame = layout.frame(at: index), frame.minY < area.maxY {
            defer { index += 1 }
            let row = rows[index]
            guard !row.seenFaces.isEmpty, case .bubble(_, let bubble) = row.row, frame.intersects(area) else { continue }
            for (face, person) in zip(row.seenFaces, row.seenPeople) {
                let x = rtl ? frame.width - face.maxX : face.minX
                faces[person.id] = SeenFace(
                    person: person, message: bubble.message.id,
                    frame: CGRect(x: frame.minX + x, y: frame.minY + face.minY, width: face.width, height: face.height), rowTop: frame.minY
                )
            }
        }
        return faces
    }

    /// Where the answer faces stand under countdowns within a screen of the view, by message and
    /// person, in the collection view's content (as `seenFaces`).
    func answerFaces(_ rows: [ChatRowLayout]) -> [UUID: [UUID: CGRect]] {
        let area = collectionView.bounds.insetBy(dx: 0, dy: -collectionView.bounds.height)
        let rtl = collectionView.effectiveUserInterfaceLayoutDirection == .rightToLeft
        var faces: [UUID: [UUID: CGRect]] = [:]
        var index = layout.firstIndex(below: area.minY) ?? rows.count
        while index < rows.count, let frame = layout.frame(at: index), frame.minY < area.maxY {
            defer { index += 1 }
            let row = rows[index]
            guard !row.answerFaces.isEmpty, case .bubble(_, let bubble) = row.row, frame.intersects(area) else { continue }
            for face in row.answerFaces {
                let x = rtl ? frame.width - face.frame.maxX : face.frame.minX
                faces[bubble.message.id, default: [:]][face.person.id] = CGRect(
                    x: frame.minX + x, y: frame.minY + face.frame.minY, width: face.frame.width, height: face.frame.height
                )
            }
        }
        return faces
    }

    /// Where a message's row starts in the new layout, if it is still there.
    private func rowTop(of message: UUID) -> CGFloat? {
        indexByMessage[message].flatMap { layout.frame(at: $0)?.minY }
    }

    /// Starts the faces' moves from `before` to where the new rows put them. Call after the new
    /// heights are set and before the rows animate; `land` goes inside that animation and
    /// `finish` in its completion. `shift`: how far the content moved under the old faces.
    /// `rebase`: rows above changed without moving on screen (an earlier page, kept in place by
    /// the anchor): each face starts from where its row stands now.
    func startSeenGlide(from before: [UUID: SeenFace], shift: CGFloat, rebase: Bool = false) -> SeenGlide? {
        // One move at a time: a read that lands while faces still glide puts them in place first.
        activeSeenGlide?.finish()
        activeSeenGlide = nil
        guard !Motion.prefersCrossfade, viewIfLoaded?.window != nil else { return nil }
        let after = seenFaces(rows)
        // Someone who answered a countdown they had read: their face moves from the seen strip
        // into the answers row of the same message (one face per person per message).
        let answers = before.values.contains { after[$0.person.id] == nil } ? answerFaces(rows) : [:]
        let glide = SeenGlide(collectionView: collectionView)
        for (id, old) in before {
            let moved = rebase ? (rowTop(of: old.message) ?? old.rowTop) - old.rowTop : 0
            let start = old.frame.offsetBy(dx: 0, dy: shift + moved)
            if let new = after[id] {
                guard new.message != old.message else { continue }
                glide.move(old.person, from: start, to: new.frame)
            } else if let answer = answers[old.message]?[id] {
                glide.answer(old.person, under: old.message, from: start, to: answer)
            } else {
                // It fades with the row it stood under, to where that row is now.
                let top = rowTop(of: old.message) ?? old.rowTop
                glide.leave(old.person, from: start, to: old.frame.offsetBy(dx: 0, dy: top - old.rowTop))
            }
        }
        for (id, new) in after where before[id] == nil { glide.arrive(id, at: new.message) }
        guard !glide.isEmpty else { return nil }
        glide.begin()
        activeSeenGlide = glide
        return glide
    }
}

/// One set of face moves (`ConversationViewController.startSeenGlide`): copies of the faces fly
/// over the history while the real faces wait hidden at their new places.
@MainActor final class SeenGlide {
    private weak var collectionView: UICollectionView?
    private var moves: [(id: UUID, copy: ChatAvatarView, target: CGRect)] = []
    private var leaves: [(copy: ChatAvatarView, target: CGRect)] = []
    private var arrivals: [UUID: Set<UUID>] = [:]
    private var holders: [ChatSeenFacesView] = []
    /// Answer faces that wait for a copy, by message (`answer`), and the cells holding them.
    private var answerHolds: [UUID: Set<UUID>] = [:]
    private var answerHolders: [ChatMessageCell] = []
    private var interval: OSSignpostIntervalState?

    init(collectionView: UICollectionView) {
        self.collectionView = collectionView
    }

    var isEmpty: Bool { moves.isEmpty && leaves.isEmpty && arrivals.isEmpty }

    func move(_ person: ChatPerson, from start: CGRect, to target: CGRect) {
        moves.append((person.id, copy(person, at: start), target))
    }

    func leave(_ person: ChatPerson, from start: CGRect, to target: CGRect) {
        leaves.append((copy(person, at: start), target))
    }

    /// A seen face that becomes an answer face under the same message: it glides there, and the
    /// answer face waits for it.
    func answer(_ person: ChatPerson, under message: UUID, from start: CGRect, to target: CGRect) {
        moves.append((person.id, copy(person, at: start), target))
        answerHolds[message, default: []].insert(person.id)
    }

    func arrive(_ person: UUID, at message: UUID) {
        arrivals[message, default: []].insert(person)
    }

    func begin() {
        interval = Signposts.signposter.beginInterval(Signposts.messagesSeenMove, "\(self.moves.count)")
    }

    private func copy(_ person: ChatPerson, at frame: CGRect) -> ChatAvatarView {
        let face = ChatAvatarView(frame: frame)
        face.isUserInteractionEnabled = false
        // Over the cells, including ones laid out during the move.
        face.layer.zPosition = 1000
        face.layer.borderWidth = 1.5
        face.layer.borderColor = Palette.background.resolvedColor(with: collectionView?.traitCollection ?? .current).cgColor
        face.show(person)
        // Round, with its initial, from its first frame: laid out before it flies.
        face.layoutIfNeeded()
        collectionView?.addSubview(face)
        return face
    }

    /// A cell that comes on screen during the move: the answer faces a copy flies to wait in it.
    func adopt(_ cell: ChatMessageCell) {
        guard let message = cell.message, let held = answerHolds[message.id], !answerHolders.contains(where: { $0 === cell }) else { return }
        cell.holdAnswerFaces(held)
        cell.heldAnswerMoved = { [weak self] person, rect in self?.retarget(person, toWindowRect: rect) }
        answerHolders.append(cell)
    }

    /// A held answer face moved while its copy flies (an answer arriving mid-glide reorders the
    /// row): the copy goes on to the new place, in the same motion (answers-polish).
    func retarget(_ person: UUID, toWindowRect rect: CGRect) {
        guard let collectionView, let i = moves.firstIndex(where: { $0.id == person }) else { return }
        let target = collectionView.convert(rect, from: nil)
        guard target != moves[i].target else { return }
        moves[i].target = target
        let copy = moves[i].copy
        Motion.animate(Motion.content) { copy.frame = target }
    }

    /// Inside the rows' animation: the real faces wait, the copies fly, leavers and newcomers fade.
    func land() {
        guard let collectionView else { return }
        let moving = Set(moves.map(\.id))
        UIView.performWithoutAnimation {
            for case let cell as ChatMessageCell in collectionView.visibleCells {
                adopt(cell)
                guard let message = cell.message, let faces = cell.seenViewIfLoaded else { continue }
                let waiting = faces.people.filter { moving.contains($0.id) }
                for person in waiting { faces.hold(person.id) }
                if !waiting.isEmpty { holders.append(faces) }
                if let arriving = arrivals[message.id] { faces.prepareArrivals(arriving) }
            }
        }
        for move in moves { move.copy.frame = move.target }
        for leave in leaves { leave.copy.frame = leave.target }
        UIView.animate(
            withDuration: Motion.crossfadeDuration, delay: 0, options: [.overrideInheritedDuration, .overrideInheritedCurve, .beginFromCurrentState]
        ) {
            for leave in self.leaves { leave.copy.alpha = 0 }
            for case let cell as ChatMessageCell in collectionView.visibleCells { cell.seenViewIfLoaded?.settleArrivals() }
        }
    }

    /// After the move: the real faces take over from their copies.
    func finish() {
        for holder in holders {
            for move in moves { holder.release(move.id) }
        }
        holders = []
        for cell in answerHolders { cell.releaseAnswerFaces() }
        answerHolders = []
        answerHolds = [:]
        for move in moves { move.copy.removeFromSuperview() }
        for leave in leaves { leave.copy.removeFromSuperview() }
        moves = []
        leaves = []
        arrivals = [:]
        if let interval { Signposts.signposter.endInterval(Signposts.messagesSeenMove, interval) }
        interval = nil
    }
}
#endif
