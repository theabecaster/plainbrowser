#if canImport(UIKit) && DEBUG
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

/// The Messages phase 0 proofs' list (docs/research/messages-proofs.md): the run's note, then
/// the four proofs. A Debug harness, plain system list. Results go to the isolated run's folder.
final class ProofHubViewController: UITableViewController {
    private weak var browser: BrowserViewController?
    private let proofs: ProofsController
    private let rows: [(id: String, title: String, detail: String)] = [
        ("embeds", "Embeds", "Walk the corpus: inline after one tap, wall or fallback"),
        ("cards", "Card build", "Instagram, YouTube and X cards under 1.5 s; Facebook oEmbed"),
        ("zoom", "Card to tab", "The mock conversation: card to tab and back"),
        ("memory", "Embeds and memory", "Ten tabs, two playing embeds, a killed embed"),
        ("ownpages", "Own pages", "YouTube's own mobile page in a tab: inline, no wall; TikTok's as a candidate"),
    ]
    private let noteField = UITextField()

    init(browser: BrowserViewController, proofs: ProofsController) {
        self.browser = browser
        self.proofs = proofs
        super.init(style: .insetGrouped)
        title = "Messages proofs"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        let close = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        close.accessibilityIdentifier = "proofHubClose"
        navigationItem.rightBarButtonItem = close
        noteField.placeholder = "Run note (place, network)"
        noteField.text = proofs.note
        noteField.clearButtonMode = .whileEditing
        noteField.returnKeyType = .done
        noteField.accessibilityIdentifier = "proofNote"
        noteField.addAction(UIAction { [weak self] _ in
            self?.proofs.note = self?.noteField.text ?? ""
        }, for: .editingChanged)
        noteField.addAction(UIAction { [weak self] _ in self?.noteField.resignFirstResponder() }, for: .editingDidEndOnExit)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "row")
        Task { [weak self, log = proofs.log] in
            // A memory run that never stopped: the app ended under it (jetsam, or a crash).
            if await log.exists("memory-running.json", in: .state) {
                await log.remove("memory-running.json", in: .state)
                await log.write(["ended": "abnormally", "found": ProofLog.stamp()], as: "memory-abnormal-\(ProofLog.stamp())")
                let alert = UIAlertController(
                    title: "Last memory run ended abnormally", message: "Plain ended while it ran (jetsam or a crash).",
                    preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                self?.present(alert, animated: true)
            }
        }
    }

    /// Opens a proof by its id (the launch argument's value), or stays on the list.
    func open(_ proof: String) {
        guard let row = rows.firstIndex(where: { $0.id == proof }) else { return }
        select(row)
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? 1 : rows.count
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        guard section == 1 else { return nil }
        let folder = proofs.log.results?.path(percentEncoded: false) ?? "none (not isolated)"
        return "Results: \(folder)\nThree fingers held anywhere bring this list back."
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath)
        cell.contentView.subviews.filter { $0 === noteField }.forEach { $0.removeFromSuperview() }
        if indexPath.section == 0 {
            var content = cell.defaultContentConfiguration()
            content.text = nil
            cell.contentConfiguration = content
            noteField.translatesAutoresizingMaskIntoConstraints = false
            cell.contentView.addSubview(noteField)
            NSLayoutConstraint.activate([
                noteField.leadingAnchor.constraint(equalTo: cell.contentView.layoutMarginsGuide.leadingAnchor),
                noteField.trailingAnchor.constraint(equalTo: cell.contentView.layoutMarginsGuide.trailingAnchor),
                noteField.topAnchor.constraint(equalTo: cell.contentView.topAnchor),
                noteField.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor),
                noteField.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
            ])
            cell.selectionStyle = .none
            cell.accessoryType = .none
            return cell
        }
        let row = rows[indexPath.row]
        var content = cell.defaultContentConfiguration()
        content.text = row.title
        content.secondaryText = row.detail
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        cell.selectionStyle = .default
        cell.accessibilityIdentifier = "proof.\(row.id)"
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == 1 else { return }
        select(indexPath.row)
    }

    private func select(_ row: Int) {
        guard let browser else { return }
        let id = rows[row].id
        Signposts.signposter.emitEvent(Signposts.proofOpen, "\(id)")
        switch id {
        case "embeds":
            navigationController?.pushViewController(EmbedProofViewController(browser: browser, proofs: proofs), animated: true)
        case "cards":
            navigationController?.pushViewController(CardProofViewController(proofs: proofs), animated: true)
        case "memory":
            navigationController?.pushViewController(MemoryProofViewController(browser: browser, proofs: proofs), animated: true)
        case "zoom":
            dismiss(animated: true) { [weak browser] in browser?.showProofConversation() }
        case "ownpages":
            dismiss(animated: true) { [weak browser] in browser?.showProofOwnPages() }
        default:
            break
        }
    }
}
#endif
