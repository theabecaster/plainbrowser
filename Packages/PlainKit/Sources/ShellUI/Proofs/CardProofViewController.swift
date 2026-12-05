#if canImport(UIKit) && DEBUG
import BrowserCore
import DesignSystem
import Messages
import PerfSignposts
import UIKit

/// One card build in the card proof's results.
nonisolated struct CardProofResult: Codable, Sendable {
    var url: String
    var platform: String
    var round: Int
    var build: CardBuild
    /// §14: ready under 1.5 s. Ready is the card with its text (platform, author, caption); the
    /// picture's time is reported beside it (`build.pictureMs`) and is no part of the pass.
    var passed: Bool
    var context: ProofContext
}

/// The card proof's file: every build, and the Facebook check.
nonisolated struct CardProofRun: Codable, Sendable {
    var results: [CardProofResult]
    var facebook: FacebookCheck?
}

/// The card build proof (docs/research/messages-proofs.md): builds the corpus' Instagram,
/// YouTube and X cards one after another, off the main thread, and shows each card as a
/// conversation draws it with its time: the card shows when its text is read, and its picture
/// fades in when it lands. §14 passes when each card's text is ready under 1.5 s on the Duo over
/// LTE; the picture's time is reported apart. Also asks Facebook's oEmbed without a token.
final class CardProofViewController: UITableViewController {
    private let proofs: ProofsController
    private let builder = CardBuilder()
    private let links = ProofCorpus.cards
    private var results: [CardProofResult] = []
    private var images: [Int: UIImage] = [:]
    /// Each build's row, by the build's id.
    private var rows: [UUID: Int] = [:]
    private var facebook: FacebookCheck?
    private var running: Task<Void, Never>?
    private static let budgetMs: Double = 1500
    /// A public Facebook post for the tokenless oEmbed check.
    private static let facebookPost = URL(string: "https://www.facebook.com/facebook/posts/10153231379946729")!

    init(proofs: ProofsController) {
        self.proofs = proofs
        super.init(style: .plain)
        title = "Card build"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        Paper.apply(to: tableView)
        tableView.register(CardProofCell.self, forCellReuseIdentifier: "card")
        tableView.separatorStyle = .none
        let run = UIBarButtonItem(title: "Run", primaryAction: UIAction { [weak self] _ in self?.run(rounds: 1) })
        run.accessibilityIdentifier = "cardRun"
        let three = UIBarButtonItem(title: "Run 3×", primaryAction: UIAction { [weak self] _ in self?.run(rounds: 3) })
        navigationItem.rightBarButtonItems = [run, three]
        navigationItem.prompt = summary()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent { running?.cancel() }
    }

    private func run(rounds: Int) {
        guard running == nil else { return }
        results = []
        images = [:]
        rows = [:]
        tableView.reloadData()
        // The builder tells of the text card off the main thread: a weak hold it may carry there.
        let screen = WeakScreen(self)
        running = Task { [weak self, builder, links, proofs] in
            for round in 1...rounds {
                for link in links {
                    guard !Task.isCancelled else { break }
                    let id = UUID()
                    let context = proofs.context()
                    // The card shows when its text is ready; the picture follows.
                    let build = await builder.build(link.url) { text in
                        Task { @MainActor in screen.value?.show(text, of: link, id: id, round: round, context: context, image: nil) }
                    }
                    let image = await Task.detached(priority: .userInitiated) {
                        build.card.imageData.flatMap(UIImage.init(data:))?.preparingForDisplay()
                    }.value
                    guard let self else { return }
                    show(build, of: link, id: id, round: round, context: context, image: image)
                }
            }
            let facebook = await builder.facebookOEmbed(Self.facebookPost)
            guard let self else { return }
            self.facebook = facebook
            navigationItem.prompt = summary()
            let file = CardProofRun(results: results, facebook: facebook)
            await proofs.log.write(file, as: "cards-\(proofs.runStamp)-\(ProofLog.stamp())")
            running = nil
        }
    }

    /// One build's row: made when the card's text is ready, then given its picture and final
    /// times. A text card that comes after its own finished build (the hop back to the main
    /// thread lost the race) is dropped.
    private func show(_ build: CardBuild, of link: ProofLink, id: UUID, round: Int, context: ProofContext, image: UIImage?) {
        let final = build.totalMs > 0
        let result = CardProofResult(
            url: link.url.absoluteString, platform: link.platform.rawValue, round: round, build: build,
            // Text that says something: an answer with nothing to read is no card.
            passed: build.failure == nil && build.source != "none"
                && (build.card.authorName ?? build.card.caption ?? build.card.title) != nil
                && (build.textMs ?? .infinity) < Self.budgetMs,
            context: context
        )
        if let row = rows[id] {
            guard final else { return }
            let hadPlace = results[row].build.card.imageAspect != nil
            results[row] = result
            images[row] = image
            let path = IndexPath(row: row, section: 0)
            if hadPlace == (build.card.imageAspect != nil), let cell = tableView.cellForRow(at: path) as? CardProofCell {
                // The same height: the picture fades into its place.
                cell.configure(result, image: image, fadesPicture: true)
            } else {
                // The picture's place opened or closed (a picture that never came).
                tableView.reloadRows(at: [path], with: .fade)
            }
        } else {
            results.append(result)
            rows[id] = results.count - 1
            images[results.count - 1] = image
            tableView.insertRows(at: [IndexPath(row: results.count - 1, section: 0)], with: .none)
        }
        navigationItem.prompt = summary()
    }

    private func summary() -> String {
        guard !results.isEmpty else { return "Tap Run: \(links.count) links, budget 1.5 s each" }
        let passed = results.filter(\.passed).count
        let sorted = results.compactMap(\.build.textMs).sorted()
        let pictures = results.compactMap(\.build.pictureMs).sorted()
        let fb = facebook.map { " · Facebook oEmbed \($0.status)\($0.hasHTML ? " html" : "")" } ?? ""
        let text = sorted.isEmpty ? "" : " · median \(Int(sorted[sorted.count / 2])) ms · max \(Int(sorted.last ?? 0)) ms"
        let picture = pictures.isEmpty ? "" : " · picture median \(Int(pictures[pictures.count / 2])) ms"
        return "\(passed)/\(results.count) text under 1.5 s\(text)\(picture)\(fb)"
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        results.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "card", for: indexPath) as! CardProofCell
        let result = results[indexPath.row]
        cell.configure(result, image: images[indexPath.row])
        return cell
    }
}

/// A weak hold on the screen, for a callback that comes off the main thread and hops back.
private nonisolated final class WeakScreen: @unchecked Sendable {
    weak var value: CardProofViewController?
    init(_ value: CardProofViewController) { self.value = value }
}

final class CardProofCell: UITableViewCell {
    private let card = PostCardView()
    private let timing = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        timing.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        timing.textColor = Palette.inkSecondary
        timing.numberOfLines = 2
        let stack = UIStackView(arrangedSubviews: [timing, card])
        stack.axis = .vertical
        stack.spacing = Spacing.xs
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Spacing.l),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -Spacing.l),
            card.widthAnchor.constraint(equalToConstant: 300),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: Spacing.s),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -Spacing.s),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ result: CardProofResult, image: UIImage?, fadesPicture: Bool = false) {
        let build = result.build
        card.configure(build.card, image: image, fadesPicture: fadesPicture)
        let mark = result.passed ? "PASS" : "FAIL"
        let picture = build.pictureMs.map { "picture \(Int($0)) ms" } ?? (build.pictureFailure.map { "no picture (\($0))" } ?? (build.totalMs > 0 ? "no picture" : "picture…"))
        timing.text = "\(mark) text \(build.textMs.map { "\(Int($0))" } ?? "-") ms (fetch \(Int(build.fetchMs)), parse \(Int(build.parseMs))) · \(picture) · \(build.source)"
            + (build.failure.map { " · \($0)" } ?? "") + " · round \(result.round)"
        timing.textColor = result.passed ? Palette.inkSecondary : Palette.coral
    }
}
#endif
