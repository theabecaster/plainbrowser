#if canImport(UIKit)
import DesignSystem
import PerfSignposts
import UIKit
import WebEngine

// MARK: - Wallet passes from pages (docs/decisions.md, "Wallet passes from pages")

extension BrowserViewController {
    /// A page's "Add to Apple Wallet": the system's Add sheet. The engine saves the pass as a download
    /// only when it can't be read or this sheet can't be shown.
    public func download(_ download: Download, addToWallet passes: WalletPasses, done: @escaping () -> Void) -> Bool {
        guard view.window != nil else { return false }
        let sheet: UIViewController
        let watcher = WalletSheetWatcher(done: done)
        // PassKit's own sheet, made by name: PassKit is loaded by then and never linked (`WalletPassKit`).
        if !passes.passes.isEmpty, let controller = WalletPassKit.addSheet(for: passes.passes, delegate: watcher) {
            sheet = controller
        } else {
            #if DEBUG
            // UI tests: the stand-in reader's passes have no `PKPass` (`WalletPassReader.standIn`).
            guard passes.passes.isEmpty, passes.count > 0 else { return false }
            sheet = WalletStandInSheet(count: passes.count) { [weak watcher] controller in watcher?.finish(controller) }
            #else
            return false
            #endif
        }
        watcher.retain(by: sheet)
        sheet.presentationController?.delegate = watcher
        Signposts.signposter.emitEvent(Signposts.walletShow, "\(passes.count, privacy: .public)")
        topPresenter.present(sheet, animated: true)
        // UIKit refused it (the screen is busy leaving).
        return sheet.presentingViewController != nil
    }
}

/// Dismisses the Add sheet when PassKit says it is finished and runs `done` once, whichever way the
/// sheet went. Its delegate by selector: PassKit is not linked.
private final class WalletSheetWatcher: NSObject, UIAdaptivePresentationControllerDelegate {
    private var done: (() -> Void)?
    nonisolated(unsafe) private static var key: UInt8 = 0

    init(done: @escaping () -> Void) {
        self.done = done
    }

    func retain(by sheet: UIViewController) {
        objc_setAssociatedObject(sheet, &Self.key, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    @objc(addPassesViewControllerDidFinish:)
    func addPassesViewControllerDidFinish(_ controller: UIViewController) {
        finish(controller)
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        end()
    }

    func finish(_ controller: UIViewController) {
        guard let presenter = controller.presentingViewController else { return end() }
        presenter.dismiss(animated: true) { [weak self] in self?.end() }
    }

    private func end() {
        let done = self.done
        self.done = nil
        done?()
    }
}

#if DEBUG
/// The Add sheet's stand-in for UI tests: PassKit shows no sheet for a pass Apple didn't sign.
private final class WalletStandInSheet: UIViewController {
    private let count: Int
    private let finish: (UIViewController) -> Void

    init(count: Int, finish: @escaping (UIViewController) -> Void) {
        self.count = count
        self.finish = finish
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .pageSheet
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.accessibilityIdentifier = "wallet.standIn"
        let label = UILabel()
        label.text = count == 1 ? "Add 1 pass to Wallet (test stand-in)" : "Add \(count) passes to Wallet (test stand-in)"
        label.numberOfLines = 0
        label.textAlignment = .center
        label.accessibilityIdentifier = "wallet.standIn.title"
        let add = UIButton(configuration: .borderedProminent(), primaryAction: UIAction(title: "Add") { [weak self] _ in
            guard let self else { return }
            self.finish(self)
        })
        add.accessibilityIdentifier = "wallet.standIn.add"
        let stack = UIStackView(arrangedSubviews: [label, add])
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
        ])
    }
}
#endif
#endif
