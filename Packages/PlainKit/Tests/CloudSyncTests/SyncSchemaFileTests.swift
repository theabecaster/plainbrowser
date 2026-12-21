import BrowserCore
import CloudKit
@testable import CloudSync
import Foundation
@testable import Storage
import Testing

/// `Config/CloudKit/Plain.ckdb` is the CloudKit schema every record Plain sends must fit. A
/// TestFlight or App Store build saves to the Production environment, which refuses a record type
/// or field it does not hold (no error shown: the record is dropped). So a new `SyncKind`, record
/// type or field fails here until the file has it, and the lead deploys it before the build ships
/// (docs/decisions.md, "iCloud sync", "Schema").
@Suite struct SyncSchemaFileTests {
    static let schemaFile = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appending(path: "../../../../Config/CloudKit/Plain.ckdb").standardizedFileURL

    /// Record type to its fields (name to CloudKit type), system fields (`___…`) left out.
    static func schema() throws -> [String: [String: String]] {
        let text = try String(contentsOf: schemaFile, encoding: .utf8)
        var types: [String: [String: String]] = [:]
        var current: String?
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("RECORD TYPE ") {
                let name = line.dropFirst("RECORD TYPE ".count).prefix { $0 != " " && $0 != "(" }
                current = String(name)
                types[String(name)] = [:]
            } else if line.hasPrefix(")") {
                current = nil
            } else if let type = current, !line.isEmpty, !line.hasPrefix("GRANT") {
                var parts = line.trimmingCharacters(in: CharacterSet(charactersIn: ",")).split(separator: " ", maxSplits: 1)
                    .map(String.init)
                guard parts.count == 2 else { continue }
                parts[0] = parts[0].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                guard !parts[0].hasPrefix("___") else { continue }
                types[type]?[parts[0]] = parts[1]
            }
        }
        return types
    }

    /// One payload of each kind with every optional value set, so the record carries every field.
    static func fullPayload(_ kind: SyncKind) -> SyncPayload {
        let url = URL(string: "https://example.com/a")!
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        return switch kind {
        case .favorite: .favorite(url: url, title: "A")
        case .favoritesOrder: .favoritesOrder([url])
        case .readingItem:
            .readingItem(SyncedReadingItem(url: url, title: "A", siteName: "S", excerpt: "E", addedAt: date, readAt: date))
        case .historyPage: .historyPage(url: url, title: "A", visits: [SyncedVisit(date: date, kind: .typed)])
        case .historyClear: .historyClear(SyncedHistoryClear(id: "c", url: url, from: date, to: date))
        case .profile: .profile(id: Profile.defaultID, name: "P", position: 1)
        case .device: .device(tabs: [DeviceTab(url: url, title: "A", profileID: Profile.defaultID, lastActiveAt: date)])
        case .package:
            .package(SyncedPackage(
                key: "1Z999", code: "1Z 999", carrier: .ups, name: "N", savedAt: date, receivedAt: date,
                sourceURL: url, sourceTitle: "T"))
        }
    }

    static func cloudKitType(_ value: Any, encrypted: Bool) -> String {
        let base: String = switch value {
        case is String: "STRING"
        case is Data: "BYTES"
        case is Date: "TIMESTAMP"
        case is [String]: "LIST<STRING>"
        case is NSNumber: "INT64"
        default: "UNKNOWN \(type(of: value))"
        }
        return encrypted ? "ENCRYPTED " + base : base
    }

    @Test func everyRecordTypeAndFieldPlainSendsIsInTheCheckedInSchema() throws {
        let schema = try Self.schema()
        var sent: [String: [String: String]] = [:]
        for kind in SyncKind.allCases {
            let type = SyncRecordCodec.recordType(of: kind)
            let record = SyncRecordCodec.record(
                for: Self.fullPayload(kind), id: CKRecord.ID(recordName: "r"), type: type, modifiedAt: Date(),
                systemFields: nil, device: SyncDeviceInfo(name: "D", kind: .phone))
            var fields: [String: String] = [:]
            for key in record.allKeys() { fields[key] = record[key].map { Self.cloudKitType($0, encrypted: false) } }
            for key in record.encryptedValues.allKeys() {
                fields[key] = record.encryptedValues[key].map { Self.cloudKitType($0, encrypted: true) }
            }
            sent[type] = fields
        }
        // `Users` is CloudKit's own type, in every container.
        #expect(Set(schema.keys) == Set(sent.keys).union(["Users"]))
        for (type, fields) in sent {
            #expect(schema[type] == fields, "\(type): Config/CloudKit/Plain.ckdb differs from what SyncRecordCodec writes")
        }
    }
}
