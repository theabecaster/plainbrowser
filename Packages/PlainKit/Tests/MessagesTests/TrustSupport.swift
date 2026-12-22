import BrowserCore
import Foundation
@testable import Messages
@testable import MessagesCore
import PlainSQLite

// What tests did with the pins before every change of one went through `settleTrust`: the same
// events, sent the same way the app sends them.
extension MessagesEngine {
    /// Puts a pin in the store as it is, and forgets the one in memory: a state no event makes.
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

    /// An entry of the account's record, as another of its phones left it, and the look at the pin
    /// that follows.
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

    /// The friend's key itself becomes the question ("identity changed" with no other key): the
    /// record names a checked key that no list of theirs has.
    func holdForReview(_ account: ID16) async { await reconcileTrust(account, key: "none", verified: true, auto: false) }

    /// A code of `key` matched for a friend already here.
    @discardableResult
    func matchCode(of account: ID16, key: Bytes32) async -> TrustAnswer {
        let code = TrustEvent.code(key: key, list: nil, shown: nil, isKept: false, evidence: .init())
        return await settleTrust([TrustItem(account: account, event: code)])[0]
    }

    /// This phone's choices about `account` that the server does not have yet.
    func pendingChoices(of account: ID16) async -> [SettingsOp] {
        await pendingSettings().filter {
            switch $0 {
            case .trust(let a, _, _, _), .trustAuto(let a, _): a == account.uuidString
            default: false
            }
        }
    }

    /// Accept (or a matched code) of the change that waits now.
    func acceptCandidate(_ account: ID16, verified: Bool) async {
        guard let list = await pin(of: account)?.candidate?.head else { return }
        guard verified else {
            await acceptChange(account, shown: list.listHash)
            return
        }
        let code = TrustEvent.code(key: list.list.accountKey, list: nil, shown: list.listHash, isKept: false, evidence: .init())
        if case .decided(let d) = await settleTrust([TrustItem(account: account, event: code)])[0], d.tookChange { await afterAccept(account) }
    }

    /// A tap on the row as it stands now, when it says this kind of change.
    func acceptKeyChange(accountID: String, devicesOnly: Bool) async {
        guard let account = ID16(uuidString: accountID), let candidate = await pin(of: account)?.candidate,
              (candidate.prompt == .devicesChanged) == devicesOnly
        else { return }
        await acceptKeyChange(accountID: accountID, changeID: Base64URL.encode(candidate.head.listHash.raw))
    }
}
