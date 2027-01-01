import BrowserCore
import Foundation
@testable import Messages
@testable import MessagesCore
import PlainSQLite

extension ListSource {
    /// Of a phone whose queue never began again.
    static func queueRow(q: UInt64) -> ListSource { .queueRow(QueuePlace(count: 1, number: q)) }
}

// Shorthands for the trust events tests send through `settleTrust`, as the app does.
extension MessagesEngine {
    /// A state no event makes.
    func storePin(_ t: ContactTrust) async {
        guard let store = scope?.store else { return }
        let state: Int64 = switch t.state { case .tofu: 0; case .verified: 1; case .changed: 2 }
        let candidate = t.candidate.map { SignedBlob.encode($0.head.dl, $0.head.sig) }
        try? await store.write { db in
            try db.execute(
                sql: "UPDATE contact SET trust_record = ?, key_state = ?, candidate_list = ? WHERE account_id = ?",
                arguments: [t.record(), state, candidate, t.accountID.uuidString]
            )
        }
        scope?.trust = TrustCache()
        await pin(of: t.accountID)
    }

    /// As another of its phones left it, and the look at the pin that follows.
    func reconcileTrust(_ account: ID16, key: String, verified: Bool, auto: Bool) async {
        guard let store = scope?.store else { return }
        try? await store.write { db in
            var record = Self.settingsJSON(try db.engineValue("settings.record"))
            var trust = (record["trust"] as? [String: Any]) ?? [:]
            trust[account.uuidString] = ["key": key, "verified": verified, "auto": auto]
            record["trust"] = trust
            try db.setEngineValue("settings.record", Self.settingsData(record))
            // This phone's own choices about the friend would go on top.
            let pending = (try db.engineValue("settings.pending")).flatMap { try? JSONDecoder().decode([SettingsOp].self, from: $0) } ?? []
            let others = pending.filter {
                switch $0 {
                case .trust(let a, _, _, _), .trustAuto(let a, _): a != account.uuidString
                default: true
                }
            }
            try db.setEngineValue("settings.pending", others.isEmpty ? nil : try JSONEncoder().encode(others))
        }
        scope?.lastSettings = nil
        await compareWithRecord([account: TrustEntry(key: key, mark: verified ? .checked : auto ? .auto : .accepted)])
    }

    /// "Identity changed" with no other key: the record names a checked key that no list of theirs
    /// has.
    func holdForReview(_ account: ID16) async { await reconcileTrust(account, key: "none", verified: true, auto: false) }

    @discardableResult
    func matchCode(of account: ID16, key: Bytes32) async -> TrustAnswer {
        let code = TrustEvent.code(key: key, list: nil, shown: nil)
        return await settleTrust([TrustItem(account: account, event: code)])[0]
    }

    func pendingChoices(of account: ID16) async -> [SettingsOp] {
        await pendingSettings().filter {
            switch $0 {
            case .trust(let a, _, _, _), .trustAuto(let a, _): a == account.uuidString
            default: false
            }
        }
    }

    func acceptCandidate(_ account: ID16, verified: Bool) async {
        guard let list = await pin(of: account)?.candidate?.head else { return }
        guard verified else {
            await acceptChange(account, shown: list.listHash)
            return
        }
        let code = TrustEvent.code(key: list.list.accountKey, list: nil, shown: list.listHash)
        if case .decided(let d) = await settleTrust([TrustItem(account: account, event: code)])[0], d.tookChange { await afterAccept(account) }
    }

    func acceptKeyChange(accountID: String, devicesOnly: Bool) async {
        guard let account = ID16(uuidString: accountID), let candidate = await pin(of: account)?.candidate,
              (candidate.prompt == .devicesChanged) == devicesOnly
        else { return }
        try? await acceptKeyChange(accountID: accountID, changeID: Base64URL.encode(candidate.head.listHash.raw))
    }
}
