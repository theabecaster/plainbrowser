#!/usr/bin/env python3
"""Fixture tests for scripts/lib/pane_gate_lint.py.

Verifies positive (must flag) and negative (must allow) snippets for every deferred closure opener,
post-`await` flow, `.user)` / `PaneCause.user` form, user-input closure form, and allowlist entry.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pane_gate_lint as lint  # noqa: E402


# Positive cases: every deferred opener and post-await form MUST flag `cause: .user`.
POSITIVE_CASES = [
    (
        "Task trailing",
        """
        func f() {
            Task {
                openSidePane(cause: .user)
            }
        }
        """,
        "inside Task",
    ),
    (
        "Task with priority",
        """
        func f() {
            Task(priority: .userInitiated) { [weak self] in
                self?.closeSidePane(animated: true, cause: .user)
            }
        }
        """,
        "inside Task",
    ),
    (
        "Task.detached",
        """
        func f() {
            Task.detached {
                openSidePane(cause: .user)
            }
        }
        """,
        "inside Task.detached",
    ),
    (
        "Task.detached with priority",
        """
        func f() {
            Task.detached(priority: .utility) {
                openSidePane(cause: .user)
            }
        }
        """,
        "inside Task.detached",
    ),
    (
        "DispatchQueue.main.async",
        """
        func f() {
            DispatchQueue.main.async {
                showMessages(cause: .user)
            }
        }
        """,
        "inside async",
    ),
    (
        "queue.async(execute:)",
        """
        func f() {
            queue.async(execute: {
                showMessages(cause: .user)
            })
        }
        """,
        "inside async",
    ),
    (
        "DispatchQueue.main.asyncAfter",
        """
        func f() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                givePageItsRoom(for: .outside, cause: .user)
            }
        }
        """,
        "inside asyncAfter",
    ),
    (
        "asyncAfter(execute:)",
        """
        func f() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: {
                givePageItsRoom(for: .outside, cause: .user)
            })
        }
        """,
        "inside asyncAfter",
    ),
    (
        "afterSheetsClose",
        """
        func f() {
            afterSheetsClose { [weak self] in
                self?.openMessages(conversationID: id, cause: .user)
            }
        }
        """,
        "inside afterSheetsClose",
    ),
    (
        "closeSheet trailing",
        """
        func f() {
            closeSheet { [weak self] in
                self?.openMessages(conversationID: id, cause: .user)
            }
        }
        """,
        "inside closeSheet",
    ),
    (
        "closeSheet with args",
        """
        func f() {
            closeSheet(animated: true) {
                openSidePane(cause: .user)
            }
        }
        """,
        "inside closeSheet",
    ),
    (
        "dismiss(animated:) trailing",
        """
        func f() {
            dismiss(animated: true) { [weak self] in
                self?.openMessages(cause: .user)
            }
        }
        """,
        "inside dismiss(animated:)",
    ),
    (
        "dismiss(animated:completion:)",
        """
        func f() {
            dismiss(animated: false, completion: {
                openMessages(cause: .user)
            })
        }
        """,
        "inside completion:",
    ),
    (
        "completion: labeled",
        """
        func f() {
            Motion.animate(Motion.quick, changes: {
                view.alpha = 1
            }, completion: {
                setSidePane(open: false, flicked: false, cause: .user)
            })
        }
        """,
        "inside completion:",
    ),
    (
        "UIView.animate trailing completion after animations:",
        """
        func f() {
            UIView.animate(withDuration: 0.2, animations: { view.alpha = 0 }) { _ in
                setMessagesOpen(false, cause: .user)
            }
        }
        """,
        "inside completion:",
    ),
    (
        "completionHandler labeled",
        """
        func f() {
            provider.loadObject(ofClass: URL.self, completionHandler: { _, _ in
                openDroppedLinks(urls, private: false, cause: .user)
            })
        }
        """,
        "inside completionHandler",
    ),
    (
        "setCompletionBlock",
        """
        func f() {
            CATransaction.setCompletionBlock {
                setMessagesOpen(false, cause: .user)
            }
        }
        """,
        "inside setCompletionBlock",
    ),
    (
        "loadObject trailing",
        """
        func f() {
            provider.loadObject(ofClass: URL.self) { item, _ in
                openDroppedLinks([url], private: false, cause: .user)
            }
        }
        """,
        "inside loadObject",
    ),
    (
        "loadItem trailing",
        """
        func f() {
            provider.loadItem(forTypeIdentifier: "public.url") { item, _ in
                openDroppedLinks([url], private: false, cause: .user)
            }
        }
        """,
        "inside loadItem",
    ),
    (
        "Combine sink trailing",
        """
        func f() {
            publisher.sink { _ in
                showSidePaneSection(.history, cause: .user)
            }
        }
        """,
        "inside sink",
    ),
    (
        "Combine sink receiveValue",
        """
        func f() {
            publisher.sink(receiveCompletion: { _ in }, receiveValue: { _ in
                showSidePaneSection(.history, cause: .user)
            })
        }
        """,
        "inside sink",
    ),
    (
        "NotificationCenter addObserver(forName:) trailing",
        """
        func f() {
            NotificationCenter.default.addObserver(forName: .myEvent, object: nil, queue: .main) { _ in
                closeSidePane(animated: true, cause: .user)
            }
        }
        """,
        "inside addObserver(forName:",
    ),
    (
        "NotificationCenter addObserver(forName:using:)",
        """
        func f() {
            NotificationCenter.default.addObserver(forName: .myEvent, object: nil, queue: .main, using: { _ in
                closeSidePane(animated: true, cause: .user)
            })
        }
        """,
        "inside addObserver(forName:",
    ),
    (
        "onOpen property assignment",
        """
        func f() {
            host.onOpenConversation = { id in
                self.openMessages(conversationID: id, cause: .user)
            }
        }
        """,
        "inside onOpenConversation =",
    ),
    (
        "on... property assignment",
        """
        func f() {
            host.onSignedIn = {
                self.openMessages(cause: .user)
            }
        }
        """,
        "inside onSignedIn =",
    ),
    (
        "typed var on... assignment",
        """
        func f() {
            var onReady: (() -> Void)? = {
                self.openMessages(cause: .user)
            }
        }
        """,
        "inside onReady =",
    ),
    (
        "trailing closure on *Completion function",
        """
        func f() {
            runWithCompletion(id) {
                openSidePane(cause: .user)
            }
        }
        """,
        "inside runWithCompletion",
    ),
    (
        "trailing closure on *Handler function",
        """
        func f() {
            registerHandler {
                openSidePane(cause: .user)
            }
        }
        """,
        "inside registerHandler",
    ),
    (
        "trailing closure on *Ended function",
        """
        func f() {
            whenTransitionEnded(tag) {
                setMessagesOpen(false, cause: .user)
            }
        }
        """,
        "inside whenTransitionEnded",
    ),
    (
        "trailing closure on *Finished function",
        """
        func f() {
            afterLoadFinished {
                givePageItsRoom(for: .outside, cause: .user)
            }
        }
        """,
        "inside afterLoadFinished",
    ),
    (
        "after await in async func",
        """
        func f() async {
            _ = await check()
            openSidePane(cause: .user)
        }
        """,
        "after await",
    ),
    (
        "after await inside nested if block",
        """
        func f() async {
            if flag {
                _ = await check()
            }
            givePageItsRoom(for: .outside, cause: .user)
        }
        """,
        "after await",
    ),
    (
        "after await inside synchronous closure",
        """
        func f() async {
            _ = await check()
            items.forEach { _ in
                perform(cmd, cause: .user)
            }
        }
        """,
        "after await",
    ),
    (
        "explicit PaneCause.user inside Task",
        """
        func f() {
            Task {
                openSidePane(cause: PaneCause.user)
            }
        }
        """,
        "inside Task",
    ),
    (
        "unlabeled .user) to pane mutator inside Task",
        """
        func f() {
            Task {
                openSidePane(.user)
            }
        }
        """,
        "inside Task",
    ),
    (
        "Task nested inside UIAction still flags",
        """
        func f() {
            let a = UIAction(title: "Go") { _ in
                Task {
                    openSidePane(cause: .user)
                }
            }
        }
        """,
        "inside Task",
    ),
    (
        "await inside UIAction still flags",
        """
        func f() {
            let a = UIAction(title: "Go") { _ in
                _ = await check()
                openSidePane(cause: .user)
            }
        }
        """,
        "after await",
    ),
    (
        "Plain/ file perform after await",
        """
        func handle() async {
            _ = await load()
            browser.perform(command, cause: .user)
        }
        """,
        "after await",
    ),
    (
        "deferred opener label 300+ chars before { in long argument list",
        (
            "func f() {\n"
            "    NotificationCenter.default.addObserver(\n"
            "        forName: .myEvent,\n"
            + ("        extraArg: someLongArgumentValueName,\n" * 6)
            + "        queue: .main\n"
            "    ) { _ in\n"
            "        closeSidePane(animated: true, cause: .user)\n"
            "    }\n"
            "}\n"
        ),
        "inside addObserver(forName:",
    ),
    (
        "Task opener more than 512 chars before { due to intervening comment",
        (
            "func f() {\n"
            "    Task /* " + ("comment " * 80) + "*/ {\n"
            "        openSidePane(cause: .user)\n"
            "    }\n"
            "}\n"
        ),
        "inside Task",
    ),
    (
        "UIView.animate with long animations body before trailing completion",
        (
            "func f() {\n"
            "    UIView.animate(withDuration: 0.2, animations: {\n"
            + ("        view.alpha = 0.5\n" * 260)
            + "    }) { _ in\n"
            "        openSidePane(cause: .user)\n"
            "    }\n"
            "}\n"
        ),
        "inside completion:",
    ),
    (
        "asyncAfter with argument list longer than 4096 chars",
        (
            "func f() {\n"
            "    DispatchQueue.main.asyncAfter(\n"
            "        deadline: .now() + 0.2\n"
            + ("            + TimeInterval(0.0001)\n" * 140)
            + "    ) {\n"
            "        openSidePane(cause: .user)\n"
            "    }\n"
            "}\n"
        ),
        "inside asyncAfter",
    ),
]


# Negative cases: `.late(...)` in every deferred opener, synchronous calls, and every user-input
# closure form MUST pass with zero violations.
NEGATIVE_CASES = [
    (
        "Task with .late",
        """
        func f() {
            let ticket = sidePaneUI.ticket()
            Task {
                openSidePane(cause: .late(ticket, door: "test"))
            }
        }
        """,
    ),
    (
        "Task.detached with .late",
        """
        func f() {
            let ticket = sidePaneUI.ticket()
            Task.detached {
                openSidePane(cause: .late(ticket, door: "test"))
            }
        }
        """,
    ),
    (
        "async and asyncAfter with .late",
        """
        func f() {
            let ticket = sidePaneUI.ticket()
            DispatchQueue.main.async {
                showMessages(cause: .late(ticket, door: "test"))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                closeSidePane(animated: true, cause: .late(ticket, door: "test"))
            }
        }
        """,
    ),
    (
        "afterSheetsClose / closeSheet / dismiss with .late",
        """
        func f() {
            let ticket = sidePaneUI.ticket()
            afterSheetsClose { self.openMessages(cause: .late(ticket, door: "test")) }
            closeSheet { self.openMessages(cause: .late(ticket, door: "test")) }
            dismiss(animated: true) { self.openMessages(cause: .late(ticket, door: "test")) }
        }
        """,
    ),
    (
        "completion / completionHandler / setCompletionBlock with .late",
        """
        func f() {
            let ticket = sidePaneUI.ticket()
            UIView.animate(withDuration: 0.2, animations: {}) { _ in
                setMessagesOpen(false, cause: .late(ticket, door: "test"))
            }
            provider.loadObject(ofClass: URL.self, completionHandler: { _, _ in
                openDroppedLinks([], private: false, cause: .late(ticket, door: "test"))
            })
            CATransaction.setCompletionBlock {
                setSidePane(open: false, flicked: false, cause: .late(ticket, door: "test"))
            }
        }
        """,
    ),
    (
        "loadObject / loadItem / sink / addObserver with .late",
        """
        func f() {
            let ticket = sidePaneUI.ticket()
            provider.loadObject(ofClass: URL.self) { _, _ in
                openDroppedLinks([], private: false, cause: .late(ticket, door: "test"))
            }
            provider.loadItem(forTypeIdentifier: "public.url") { _, _ in
                openDroppedLinks([], private: false, cause: .late(ticket, door: "test"))
            }
            pub.sink { _ in
                showSidePaneSection(.reader, cause: .late(ticket, door: "test"))
            }
            NotificationCenter.default.addObserver(forName: .x, object: nil, queue: .main) { _ in
                closeSidePane(animated: true, cause: .late(ticket, door: "test"))
            }
        }
        """,
    ),
    (
        "on... assignment and *Completion/*Handler/*Ended/*Finished with .late",
        """
        func f() {
            let ticket = sidePaneUI.ticket()
            host.onOpen = { self.openMessages(cause: .late(ticket, door: "test")) }
            runWithCompletion { self.openSidePane(cause: .late(ticket, door: "test")) }
            registerHandler { self.openSidePane(cause: .late(ticket, door: "test")) }
            whenEnded { self.openSidePane(cause: .late(ticket, door: "test")) }
            whenFinished { self.openSidePane(cause: .late(ticket, door: "test")) }
        }
        """,
    ),
    (
        "synchronous user gesture target",
        """
        @objc func panned(_ pan: UIPanGestureRecognizer) {
            settle(to: .takeOver, cause: .user)
        }
        """,
    ),
    (
        "synchronous call before await in async func",
        """
        func f() async {
            openSidePane(cause: .user)
            _ = await finishLater()
        }
        """,
    ),
    (
        "synchronous call after separate Task block with await",
        """
        func f() {
            Task {
                _ = await work()
            }
            openSidePane(cause: .user)
        }
        """,
    ),
    (
        "UIAction trailing closure",
        """
        func f() {
            let action = UIAction { [weak self] _ in
                self?.closeSidePane(animated: true, cause: .user)
            }
        }
        """,
    ),
    (
        "UIAction(...) trailing closure",
        """
        func f() {
            let action = UIAction(title: "Full Width", image: UIImage(systemName: "arrow")) { [weak self] _ in
                self?.toggleSidePaneTakeOver(cause: .user)
            }
        }
        """,
    ),
    (
        "UIAction(handler:) labeled closure",
        """
        func f() {
            let action = UIAction(title: "Messages", handler: { [weak self] _ in
                self?.showMessages(cause: .user)
            })
        }
        """,
    ),
    (
        "button.addAction(UIAction) and addAction trailing",
        """
        func f() {
            button.addAction(UIAction { [weak self] _ in
                self?.closeSidePane(animated: true, cause: .user)
            }, for: .primaryActionTriggered)
            button.addAction(for: .primaryActionTriggered) { [weak self] _ in
                self?.openSidePane(cause: .user)
            }
        }
        """,
    ),
    (
        "primaryAction labeled closure",
        """
        func f() {
            let b = UIButton(primaryAction: UIAction { [weak self] _ in
                self?.openSidePane(cause: .user)
            })
            let c = CustomButton(primaryAction: { [weak self] in
                self?.openSidePane(cause: .user)
            })
        }
        """,
    ),
    (
        "UIAction built inside async deferred menu Task",
        """
        func menu() {
            Task {
                let items = await fetch()
                completion([UIAction(title: "Open") { [weak self] _ in
                    self?.openTabFromOtherDevice(url, cause: .user)
                }])
            }
        }
        """,
    ),
    (
        "comments and strings mentioning cause: .user inside Task",
        """
        func f() {
            Task {
                // openSidePane(cause: .user)
                let note = "cause: .user"
                _ = note
            }
        }
        """,
    ),
    (
        "unrelated enum .user) inside Task",
        """
        func f() {
            Task {
                recordMessage(role: .user)
            }
        }
        """,
    ),
]


TIMING_BUDGET_SECONDS = 10.0


def _build_synthetic_large_source(target_lines: int = 20000) -> str:
    """Build a synthetic Swift file of nested closures for the linear-time guard."""
    block = (
        "func benchBlock_{i}(flag: Bool) async {{\n"
        "    if flag {{\n"
        "        items.forEach {{ item in\n"
        "            let action = UIAction(title: \"Tap\") {{ _ in\n"
        "                if item.isReady {{\n"
        "                    work(value: item.id) {{ result in\n"
        "                        switch result {{\n"
        "                        case .ok:\n"
        "                            update(item)\n"
        "                        case .none:\n"
        "                            break\n"
        "                        }}\n"
        "                    }}\n"
        "                }}\n"
        "            }}\n"
        "            _ = action\n"
        "        }}\n"
        "    }}\n"
        "}}\n\n"
    )
    blocks = target_lines // 20
    return "".join(block.format(i=i) for i in range(blocks))


def run_tests() -> int:
    failures = []

    for name, snippet, expected_reason in POSITIVE_CASES:
        violations = lint.scan_source(snippet, rel_repo="Fixture.swift")
        if not violations:
            failures.append(f"FAIL [positive] {name}: expected violation ({expected_reason}), got none")
            continue
        reasons = [v[3] for v in violations]
        if expected_reason not in reasons:
            failures.append(
                f"FAIL [positive] {name}: expected reason {expected_reason!r}, got {reasons!r}"
            )

    for name, snippet in NEGATIVE_CASES:
        violations = lint.scan_source(snippet, rel_repo="Fixture.swift")
        if violations:
            failures.append(f"FAIL [negative] {name}: unexpected violations: {violations!r}")

    # Allowlist matching (both repo-relative and ShellUI-relative, including `init`).
    allow_snippet = """
    final class Demo {
        init() {
            handle.onHide = {
                closeSidePane(animated: true, cause: .user)
            }
        }
    }
    """
    if not lint.scan_source(allow_snippet, rel_repo="Packages/PlainKit/Sources/ShellUI/Demo.swift", rel_shell="Demo.swift"):
        failures.append("FAIL [allowlist] unallowlisted init onHide should flag")
    if lint.scan_source(
        allow_snippet,
        rel_repo="Packages/PlainKit/Sources/ShellUI/Demo.swift",
        rel_shell="Demo.swift",
        allowed={("Packages/PlainKit/Sources/ShellUI/Demo.swift", "init")},
    ):
        failures.append("FAIL [allowlist] repo-relative allowlist for init should suppress violation")
    if lint.scan_source(
        allow_snippet,
        rel_repo="Packages/PlainKit/Sources/ShellUI/Demo.swift",
        rel_shell="Demo.swift",
        allowed={("Demo.swift", "init")},
    ):
        failures.append("FAIL [allowlist] ShellUI-relative allowlist for init should suppress violation")

    synthetic_src = _build_synthetic_large_source(20000)
    t0 = time.monotonic()
    synthetic_violations = lint.scan_source(synthetic_src, rel_repo="SyntheticLarge.swift")
    elapsed = time.monotonic() - t0
    if synthetic_violations:
        failures.append(
            f"FAIL [timing] synthetic 20k-line file produced unexpected violations: {synthetic_violations[:3]!r}"
        )
    if elapsed > TIMING_BUDGET_SECONDS:
        failures.append(
            f"FAIL [timing] synthetic 20k-line scan took {elapsed:.2f}s (budget {TIMING_BUDGET_SECONDS:.1f}s)"
        )

    if failures:
        for line in failures:
            print(line, file=sys.stderr)
        return 1
    print(
        f"pane_gate_lint_test: ok ({len(POSITIVE_CASES)} positive, "
        f"{len(NEGATIVE_CASES)} negative, allowlist, 20k-line {elapsed:.2f}s)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(run_tests())
