// The countdown's state tables, row by row: each row is a branch of the reducer (its coverage tag),
// a property, or stated as outside the model with the reason. The tests check that every row of
// §13.3 and §13.4 of docs/research/chat-timer-plan.md is listed here and that the explorer reached
// every modeled row.

enum Rules {
    enum How: Sendable {
        case branch(String)      // a reducer branch, tagged with this coverage key
        case property(String)    // an invariant in Properties.swift
        case outside(String)     // not in the model, and why
    }

    static let reminder: [(String, How)] = [
        ("1", .branch("13.3#1")),
        ("2", .branch("13.3#2")),
        ("3", .branch("13.3#3")),
        ("4", .outside("the budget ranks several countdowns against 20 places; the model has one countdown (CR.reminderBudget)")),
        ("5", .branch("13.3#5")),
        ("6", .property("consumedStaysConsumed")),
        ("7", .branch("13.3#7")),
    ]

    static let card: [(String, How)] = [
        ("1", .branch("13.4#1")),
        ("2", .branch("13.4#2")),
        ("3", .branch("13.4#3")),
        ("4", .branch("13.4#4")),
        ("5", .branch("13.4#5")),
        ("6", .branch("13.4#6")),
        ("7", .branch("13.4#7")),
        ("8a", .branch("13.4#8a")),
        ("8left", .branch("13.4#8left")),
        ("8", .branch("13.4#8")),
        ("9", .outside("room needs three cards of different countdowns; the model has one countdown (CR.extraLocalCardsEnded)")),
        ("10", .branch("13.4#10")),
        ("11", .branch("13.4#11")),
        ("12", .branch("13.4#12")),
        ("13", .branch("13.4#13")),
        ("14", .outside("unreachable: a device gets one start, never retried (§13.5 step 3); the branch is kept and tested by CR.duplicatePushedCardsKeepOne")),
    ]

    static var branches: [String] {
        (reminder + card).compactMap { if case .branch(let k) = $0.1 { k } else { nil } }
    }
}
