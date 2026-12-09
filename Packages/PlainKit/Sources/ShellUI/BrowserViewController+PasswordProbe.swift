#if canImport(UIKit) && DEBUG
import AuthenticationServices
import BrowserCore
import DesignSystem
import Foundation
import LocalAuthentication
import UIKit
import WebEngine
import WebKit

// MARK: - The password save probe (Debug only)

/// The device probe of iOS's own password saving (docs/research/passwords-probe.md), shown with
/// `-PlainPasswordSaveProbe` in Debug builds. It answers, on a phone with the web-browser
/// entitlement, what the design's choice between handing saves to iOS and Plain's own store
/// waits on: does `ASCredentialDataManager.save` work for a browser, and does iOS already ask
/// by itself when a password form is sent.
///
/// A person drives it: the system's sheets need a tap. Every step and every answer is a line in
/// one label (`passwords.probe`), also written to the app's temporary folder. The one thing it
/// can save is a throwaway login for `example.com`, and only on the person's tap on Call Save.
@MainActor
final class PasswordSaveProbeController: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private weak var browser: BrowserViewController?
    private let pool: WebViewPool
    private let slot = WebViewPool.AuxiliarySlot()
    private let overlay = UIView()
    private let report = UILabel()
    private let reportScroll = UIScrollView()
    private let showButton = UIButton(type: .system)
    private var formView: WKWebView?
    private var lines: [String] = []
    private let started = Date()
    /// What the person did last, for the "iOS asked" and "did not ask" buttons.
    private var lastAction = "launch"
    private var isSaving = false
    private var wentInactiveWhileSaving = false
    private var observers: [NSObjectProtocol] = []

    init(browser: BrowserViewController, pool: WebViewPool) {
        self.browser = browser
        self.pool = pool
        super.init()
        build(in: browser.view)
        watchTheApp()
        sayHello()
        // A launch with no tab opens the search field: its keyboard would sit over the forms.
        Task { [weak browser] in
            try? await Task.sleep(for: .seconds(1))
            browser?.view.endEditing(true)
        }
    }

    // MARK: Building

    private func button(_ title: String, _ identifier: String, _ action: Selector) -> UIButton {
        var configuration = UIButton.Configuration.bordered()
        configuration.title = title
        configuration.buttonSize = .small
        let button = UIButton(configuration: configuration)
        button.accessibilityIdentifier = identifier
        button.addTarget(self, action: action, for: .touchUpInside)
        return button
    }

    private func build(in view: UIView) {
        overlay.backgroundColor = .systemBackground
        overlay.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(overlay)

        report.numberOfLines = 0
        report.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        report.accessibilityIdentifier = PasswordSaveProbe.Identifier.report
        report.translatesAutoresizingMaskIntoConstraints = false
        reportScroll.translatesAutoresizingMaskIntoConstraints = false
        reportScroll.addSubview(report)

        let actions = UIStackView(arrangedSubviews: [
            button("Call Save", PasswordSaveProbe.Identifier.save, #selector(callSave)),
            button("Sign-in Form", PasswordSaveProbe.Identifier.signInForm, #selector(showSignIn)),
            button("Sign-up Form", PasswordSaveProbe.Identifier.signUpForm, #selector(showSignUp)),
        ])
        let answers = UIStackView(arrangedSubviews: [
            button("iOS Asked", PasswordSaveProbe.Identifier.sawPrompt, #selector(sawPrompt)),
            button("iOS Did Not Ask", PasswordSaveProbe.Identifier.sawNothing, #selector(sawNothing)),
            button("Use Browser", PasswordSaveProbe.Identifier.hide, #selector(hide)),
        ])
        for row in [actions, answers] {
            row.axis = .horizontal
            row.spacing = 6
            row.distribution = .fillEqually
            row.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(row)
        }
        overlay.addSubview(reportScroll)

        showButton.setTitle("Probe", for: .normal)
        showButton.accessibilityIdentifier = PasswordSaveProbe.Identifier.show
        showButton.backgroundColor = .systemBackground
        showButton.layer.cornerRadius = 8
        showButton.isHidden = true
        showButton.addTarget(self, action: #selector(show), for: .touchUpInside)
        showButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(showButton)

        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            overlay.topAnchor.constraint(equalTo: view.topAnchor),
            overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            overlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            actions.topAnchor.constraint(equalTo: safe.topAnchor, constant: 4),
            actions.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 8),
            actions.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -8),
            answers.topAnchor.constraint(equalTo: actions.bottomAnchor, constant: 6),
            answers.leadingAnchor.constraint(equalTo: actions.leadingAnchor),
            answers.trailingAnchor.constraint(equalTo: actions.trailingAnchor),
            reportScroll.topAnchor.constraint(equalTo: answers.bottomAnchor, constant: 6),
            reportScroll.leadingAnchor.constraint(equalTo: actions.leadingAnchor),
            reportScroll.trailingAnchor.constraint(equalTo: actions.trailingAnchor),
            reportScroll.heightAnchor.constraint(equalTo: safe.heightAnchor, multiplier: 0.3),
            report.topAnchor.constraint(equalTo: reportScroll.contentLayoutGuide.topAnchor),
            report.bottomAnchor.constraint(equalTo: reportScroll.contentLayoutGuide.bottomAnchor),
            report.leadingAnchor.constraint(equalTo: reportScroll.contentLayoutGuide.leadingAnchor),
            report.trailingAnchor.constraint(equalTo: reportScroll.contentLayoutGuide.trailingAnchor),
            report.widthAnchor.constraint(equalTo: reportScroll.frameLayoutGuide.widthAnchor),
            showButton.topAnchor.constraint(equalTo: safe.topAnchor, constant: 4),
            showButton.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -8),
            showButton.widthAnchor.constraint(equalToConstant: 64),
        ])
    }

    // MARK: The report

    private func say(_ line: String) {
        lines.append(String(format: "%5.1f  ", Date().timeIntervalSince(started)) + line)
        let text = lines.joined(separator: "\n")
        report.text = text
        reportScroll.layoutIfNeeded()
        let bottom = max(0, reportScroll.contentSize.height - reportScroll.bounds.height)
        reportScroll.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        // Also in a file the lead can pull off the phone. Off the main thread.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(PasswordSaveProbe.reportFileName)
        Task.detached(priority: .utility) { try? Data(text.utf8).write(to: file, options: .atomic) }
    }

    private func sayHello() {
        let bundle = Bundle.main.bundleIdentifier ?? "?"
        say("probe: iOS \(UIDevice.current.systemVersion), bundle \(bundle)")
        say("entitlement (by bundle id): \(WebBrowserEntitlement.isPresent ? "yes" : "NO: this build can't answer; use the granted id")")
        say("passcode: \(LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) ? "set" : "NONE: iOS keeps no passwords without one")")
        say("api: available (ASCredentialDataManager, iOS 26.2+)")
        say("next: 1) Sign-in Form, type, send. 2) Sign-up Form. 3) Call Save. After each: iOS Asked or iOS Did Not Ask.")
    }

    private func watchTheApp() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.isSaving { self.wentInactiveWhileSaving = true }
                    self.say("app: went inactive (after: \(self.lastAction))")
                }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.say("app: active again") }
            },
        ]
    }

    // MARK: The person's buttons

    @objc private func sawPrompt() { say("PERSON: iOS showed a prompt or sheet after: \(lastAction)") }
    @objc private func sawNothing() { say("PERSON: iOS showed nothing after: \(lastAction)") }

    @objc private func hide() {
        overlay.isHidden = true
        showButton.isHidden = false
        browser?.view.bringSubviewToFront(showButton)
        lastAction = "using the browser"
        say("probe: hidden; the browser is in use (sign in on a real site, then open Probe and answer)")
    }

    @objc private func show() {
        overlay.isHidden = false
        showButton.isHidden = true
    }

    // MARK: The forms

    @objc private func showSignIn() { showForm(.signIn) }
    @objc private func showSignUp() { showForm(.signUp) }

    private func showForm(_ form: PasswordSaveProbe.Form) {
        formView?.removeFromSuperview()
        // The pool's own auxiliary web view: the tabs' data store and identity, none of Plain's
        // page scripts. Its page is the probe's text, under an https address, with no network.
        let webView = pool.auxiliaryWebView(in: slot) { configuration in
            configuration.userContentController.add(WeakHandler(self), name: "probe")
        }
        webView.navigationDelegate = self
        webView.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: reportScroll.bottomAnchor, constant: 6),
            webView.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
        ])
        formView = webView
        lastAction = "\(form.rawValue) form shown"
        say("form: \(form.rawValue) at https://\(PasswordSaveProbe.host)/ (type by hand; note what the keyboard's bar offers)")
        webView.loadHTMLString(PasswordSaveProbe.page(form), baseURL: URL(string: "https://\(PasswordSaveProbe.host)/"))
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let text = message.body as? String, text.utf8.count < 200 else { return }
        // A field's changes would fill the report: one line per field and kind is enough.
        let line = "page: \(text)"
        if text.hasPrefix("field"), lines.contains(where: { $0.hasSuffix(line) }) { return }
        if text.hasSuffix("form sent") {
            lastAction = text
            say(line + " (does iOS ask to save? answer with the buttons)")
        } else {
            say(line)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        say("page: loaded \(webView.url?.absoluteString ?? "?")")
    }

    /// The content controller keeps its handlers alive; the probe must not be one of them.
    private final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var target: PasswordSaveProbeController?
        init(_ target: PasswordSaveProbeController) { self.target = target }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.userContentController(controller, didReceive: message)
        }
    }

    // MARK: The system's save

    @objc private func callSave() {
        guard !isSaving else { return }
        guard let window = browser?.view.window else { return say("save: no window") }
        // A throwaway password; its tail is shown so the saved entry can be told apart.
        let password = "probe-" + UUID().uuidString.prefix(8).lowercased()
        isSaving = true
        wentInactiveWhileSaving = false
        lastAction = "Call Save"
        say("save: calling ASCredentialDataManager.save for \(PasswordSaveProbe.username) @ https://\(PasswordSaveProbe.host) (password ends \(password.suffix(4)))")
        let began = Date()
        Task { [weak self] in
            var failure: (domain: String, code: Int, text: String)?
            do {
                let credential = ASPasswordCredential(user: PasswordSaveProbe.username, password: password)
                try await ASCredentialDataManager().save(
                    password: credential, for: ASAutoFillURLScope(host: PasswordSaveProbe.host), title: nil, anchor: window
                )
            } catch {
                let error = error as NSError
                failure = (error.domain, error.code, error.localizedDescription)
                if let under = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                    failure?.text += " [underlying \(under.domain) \(under.code)]"
                }
            }
            guard let self else { return }
            self.isSaving = false
            self.say(PasswordSaveProbe.saveLine(
                error: failure, seconds: Date().timeIntervalSince(began), wentInactive: self.wentInactiveWhileSaving
            ))
            self.say("next: iOS Asked or iOS Did Not Ask; then look in the Passwords app for \(PasswordSaveProbe.username) at \(PasswordSaveProbe.host)")
        }
    }
}

extension BrowserViewController {
    /// Shows the probe when the launch asked for it. Debug builds only.
    func installPasswordSaveProbeIfAsked() {
        guard ProcessInfo.processInfo.arguments.contains(PasswordSaveProbe.argument) else { return }
        passwordSaveProbe = PasswordSaveProbeController(browser: self, pool: session.pool)
    }
}
#endif
