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
    /// §14: ready under 1.5 s.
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
/// conversation draws it with its time. §14 passes when each is ready under 1.5 s on the Duo over
/// LTE. Also asks Facebook's oEmbed without a token.
final class CardProofViewController: UITableViewController {
    private let proofs: ProofsController
    private let builder = CardBuilder()
    private let links = ProofCorpus.cards
    private var results: [CardProofResult] = []
    private var images: [Int: UIImage] = [:]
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
        tableView.reloadData()
        running = Task { [weak self, builder, links, proofs] in
            for round in 1...rounds {
                for link in links {
                    guard !Task.isCancelled else { break }
                    let build = await builder.build(link.url)
                    let image = await Task.detached(priority: .userInitiated) {
                        build.card.imageData.flatMap(UIImage.init(data:))?.preparingForDisplay()
                    }.value
                    guard let self else { return }
                    let result = CardProofResult(
                        url: link.url.absoluteString, platform: link.platform.rawValue, round: round, build: build,
                        passed: build.failure == nil && build.totalMs < Self.budgetMs, context: proofs.context()
                    )
                    results.append(result)
                    images[results.count - 1] = image
                    tableView.insertRows(at: [IndexPath(row: results.count - 1, section: 0)], with: .none)
                    navigationItem.prompt = summary()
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

    private func summary() -> String {
        guard !results.isEmpty else { return "Tap Run: \(links.count) links, budget 1.5 s each" }
        let passed = results.filter(\.passed).count
        let sorted = results.map(\.build.totalMs).sorted()
        let median = sorted[sorted.count / 2]
        let fb = facebook.map { " · Facebook oEmbed \($0.status)\($0.hasHTML ? " html" : "")" } ?? ""
        return "\(passed)/\(results.count) under 1.5 s · median \(Int(median)) ms · max \(Int(sorted.last ?? 0)) ms\(fb)"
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

    func configure(_ result: CardProofResult, image: UIImage?) {
        let build = result.build
        card.configure(build.card, image: image)
        let mark = result.passed ? "PASS" : "FAIL"
        timing.text = "\(mark) \(Int(build.totalMs)) ms (fetch \(Int(build.fetchMs)), parse \(Int(build.parseMs)), image \(Int(build.imageMs))) · \(build.source)"
            + (build.failure.map { " · \($0)" } ?? "") + " · round \(result.round)"
        timing.textColor = result.passed ? Palette.inkSecondary : Palette.coral
    }
}
#endif
