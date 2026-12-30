#if canImport(UIKit) && DEBUG
import BrowserCore
import DesignSystem
import Messages
import PerfSignposts
import UIKit

nonisolated struct CardProofResult: Codable, Sendable {
    var url: String
    var platform: String
    var round: Int
    var build: CardBuild
    /// The card with its text under 1.5 s. The picture's time (`build.pictureMs`) is no part of the pass.
    var passed: Bool
    var context: ProofContext
}

nonisolated struct CardProofRun: Codable, Sendable {
    var results: [CardProofResult]
    var facebook: FacebookCheck?
}

/// Builds the corpus' Instagram, YouTube and X cards one after another, off the main thread, and shows each with its time. Also asks
/// Facebook's oEmbed without a token.
final class CardProofViewController: UITableViewController {
    private let proofs: ProofsController
    private let builder = CardBuilder()
    private let links = ProofCorpus.cards
    private var results: [CardProofResult] = []
    private var images: [Int: UIImage] = [:]
    private var rows: [UUID: Int] = [:]
    private var facebook: FacebookCheck?
    private var running: Task<Void, Never>?
    private static let budgetMs: Double = 1500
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
        // The builder calls back off the main thread.
        let screen = WeakScreen(self)
        running = Task { [weak self, builder, links, proofs] in
            for round in 1...rounds {
                for link in links {
                    guard !Task.isCancelled else { break }
                    let id = UUID()
                    let context = proofs.context()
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

    /// Called when the card's text is ready, then with its picture and final times. A text card that comes after its own finished build is
    /// dropped.
    private func show(_ build: CardBuild, of link: ProofLink, id: UUID, round: Int, context: ProofContext, image: UIImage?) {
        let final = build.totalMs > 0
        let result = CardProofResult(
            url: link.url.absoluteString, platform: link.platform.rawValue, round: round, build: build,
            // An answer with nothing to read is no card.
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
                cell.configure(result, image: image, fadesPicture: true)
            } else {
                // The picture's place opened or closed.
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
