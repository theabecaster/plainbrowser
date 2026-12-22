import BrowserCore
import CloudKit
import Foundation
import Storage

/// Plain's zones in the user's private database (docs/decisions.md, "iCloud sync"): `plain`
/// holds the profile list and each device's open tabs; each profile has a zone of its own for its
/// favorites, reading list, saved packages and history, so deleting a profile is one zone delete
/// everywhere.
public enum SyncZone {
    public static let plainName = "plain"
    static let profilePrefix = "profile-"

    public static let plain = CKRecordZone.ID(zoneName: plainName, ownerName: CKCurrentUserDefaultName)

    public static func profile(_ id: ProfileID) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: profilePrefix + id.uuidString, ownerName: CKCurrentUserDefaultName)
    }

    /// The profile a zone belongs to; nil for `plain`.
    public static func profileID(of zone: CKRecordZone.ID) -> ProfileID? {
        guard zone.zoneName.hasPrefix(profilePrefix) else { return nil }
        return UUID(uuidString: String(zone.zoneName.dropFirst(profilePrefix.count)))
    }

    /// The kinds of things `zone` holds: the profile list and devices for `plain`, the rest for a
    /// profile's zone.
    static func kinds(in zone: CKRecordZone.ID) -> Set<SyncKind> {
        let plainKinds: Set<SyncKind> = [.profile, .device]
        return zone == plain ? plainKinds : Set(SyncKind.allCases).subtracting(plainKinds)
    }

    /// Where an entity of `kind` in `profile`'s database lives.
    static func zone(for kind: SyncKind, profile: ProfileID) -> CKRecordZone.ID {
        switch kind {
        case .profile, .device: plain
        default: SyncZone.profile(profile)
        }
    }
}

/// Record types. Stored in iCloud: never rename one.
enum SyncRecordType {
    static let profile = "Profile"
    static let device = "Device"
    static let favorite = "Favorite"
    static let favoritesOrder = "FavoritesOrder"
    static let readingItem = "ReadingItem"
    static let historyPage = "HistoryPage"
    static let historyClear = "HistoryClear"
    static let package = "Package"
}

/// This device as other devices list it.
public struct SyncDeviceInfo: Sendable, Hashable {
    public var name: String
    public var kind: OtherDevice.Kind

    public init(name: String, kind: OtherDevice.Kind) {
        self.name = name
        self.kind = kind
    }
}

/// A record fetched from iCloud, decoded.
enum FetchedRecord {
    case payload(SyncPayload, modifiedAt: Date)
    case device(OtherDevice)
}

/// Plain values to CloudKit records and back. Everything that names a page or a person (URLs,
/// titles, profile and device names, visit lists, tabs, package codes, carriers and names) is in
/// `encryptedValues`: end-to-end encrypted on the device with keys in the user's iCloud Keychain
/// (end to end with Advanced Data Protection). Only dates, positions and kinds are plain fields
/// (CloudKit's own metadata is plain either way).
enum SyncRecordCodec {
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    static func recordType(of kind: SyncKind) -> String {
        switch kind {
        case .favorite: SyncRecordType.favorite
        case .favoritesOrder: SyncRecordType.favoritesOrder
        case .readingItem: SyncRecordType.readingItem
        case .historyPage: SyncRecordType.historyPage
        case .historyClear: SyncRecordType.historyClear
        case .profile: SyncRecordType.profile
        case .device: SyncRecordType.device
        case .package: SyncRecordType.package
        }
    }

    /// The record for `payload`, over the server's last system fields when there are any (so the
    /// save carries its change tag).
    static func record(
        for payload: SyncPayload, id: CKRecord.ID, type: String, modifiedAt: Date, systemFields: Data?,
        device: SyncDeviceInfo? = nil
    ) -> CKRecord {
        let record = systemFields.flatMap(decodeSystemFields).flatMap { $0.recordID == id ? $0 : nil }
            ?? CKRecord(recordType: type, recordID: id)
        let secret = record.encryptedValues
        record["modifiedAt"] = modifiedAt as NSDate
        switch payload {
        case .favorite(let url, let title):
            secret["url"] = url.absoluteString
            secret["title"] = title
        case .favoritesOrder(let urls):
            secret["urls"] = urls.map(\.absoluteString)
        case .readingItem(let item):
            secret["url"] = item.url.absoluteString
            secret["title"] = item.title
            secret["siteName"] = item.siteName
            secret["excerpt"] = item.excerpt
            record["addedAt"] = item.addedAt as NSDate
            record["readAt"] = item.readAt as NSDate?
        case .historyPage(let url, let title, let visits):
            secret["url"] = url.absoluteString
            secret["title"] = title
            secret["visits"] = (try? encoder.encode(visits)) ?? Data()
        case .historyClear(let clear):
            secret["url"] = clear.url?.absoluteString
            record["from"] = clear.from as NSDate?
            record["to"] = clear.to as NSDate
        case .profile(_, let name, let position):
            secret["name"] = name
            record["position"] = position as NSNumber
        case .device(let tabs):
            secret["tabs"] = (try? encoder.encode(tabs)) ?? Data()
            secret["name"] = device?.name ?? ""
            record["kind"] = (device?.kind ?? .phone).rawValue
        case .package(let package):
            secret["key"] = package.key
            secret["code"] = package.code
            secret["carrier"] = package.carrier.rawValue
            secret["name"] = package.name
            secret["sourceURL"] = package.sourceURL?.absoluteString
            secret["sourceTitle"] = package.sourceTitle
            record["savedAt"] = package.savedAt as NSDate
            record["receivedAt"] = package.receivedAt as NSDate?
        }
        return record
    }

    /// The value a fetched record holds; nil for a record this version can't read.
    static func decode(_ record: CKRecord) -> FetchedRecord? {
        let secret = record.encryptedValues
        let modifiedAt = record["modifiedAt"] as? Date ?? record.modificationDate ?? .distantPast
        func url(_ key: String) -> URL? { (secret[key] as? String).flatMap(URL.init(string:)) }
        switch record.recordType {
        case SyncRecordType.favorite:
            guard let address = url("url") else { return nil }
            return .payload(.favorite(url: address, title: secret["title"] as? String), modifiedAt: modifiedAt)
        case SyncRecordType.favoritesOrder:
            let urls = (secret["urls"] as? [String] ?? []).compactMap(URL.init(string:))
            return .payload(.favoritesOrder(urls), modifiedAt: modifiedAt)
        case SyncRecordType.readingItem:
            guard let address = url("url") else { return nil }
            let item = SyncedReadingItem(
                url: address, title: secret["title"] as? String, siteName: secret["siteName"] as? String,
                excerpt: secret["excerpt"] as? String, addedAt: record["addedAt"] as? Date ?? modifiedAt,
                readAt: record["readAt"] as? Date)
            return .payload(.readingItem(item), modifiedAt: modifiedAt)
        case SyncRecordType.historyPage:
            guard let address = url("url") else { return nil }
            let visits = (secret["visits"] as? Data).flatMap { try? decoder.decode([SyncedVisit].self, from: $0) } ?? []
            return .payload(.historyPage(url: address, title: secret["title"] as? String, visits: visits), modifiedAt: modifiedAt)
        case SyncRecordType.historyClear:
            guard let to = record["to"] as? Date else { return nil }
            // A page's delete whose address can't be read is dropped, never taken for a delete of
            // every page in its range.
            let page: URL?
            if let raw = secret["url"] {
                guard let address = (raw as? String).flatMap(URL.init(string:)) else { return nil }
                page = address
            } else {
                page = nil
            }
            let clear = SyncedHistoryClear(id: record.recordID.recordName, url: page, from: record["from"] as? Date, to: to)
            return .payload(.historyClear(clear), modifiedAt: modifiedAt)
        case SyncRecordType.profile:
            guard let id = UUID(uuidString: record.recordID.recordName), let name = secret["name"] as? String else { return nil }
            let position = (record["position"] as? NSNumber)?.intValue ?? 0
            return .payload(.profile(id: id, name: name, position: position), modifiedAt: modifiedAt)
        case SyncRecordType.package:
            guard let key = secret["key"] as? String, !key.isEmpty, let code = secret["code"] as? String,
                  let carrier = secret["carrier"] as? String, let name = secret["name"] as? String
            else { return nil }
            let package = SyncedPackage(
                key: key, code: code, carrier: PackageCarrier(rawValue: carrier), name: name,
                savedAt: record["savedAt"] as? Date ?? modifiedAt, receivedAt: record["receivedAt"] as? Date,
                sourceURL: url("sourceURL"), sourceTitle: secret["sourceTitle"] as? String)
            return .payload(.package(package), modifiedAt: modifiedAt)
        case SyncRecordType.device:
            let tabs = (secret["tabs"] as? Data).flatMap { try? decoder.decode([DeviceTab].self, from: $0) } ?? []
            let kind = OtherDevice.Kind(rawValue: record["kind"] as? String ?? "") ?? .phone
            // A device that sent no name is called by its kind, never "iPhone" for an iPad.
            let unnamed = switch kind {
            case .phone: String(localized: "iPhone")
            case .pad: String(localized: "iPad")
            case .mac: String(localized: "Mac")
            }
            let name = (secret["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? unnamed
            let id = record.recordID.recordName
            // The server's clock first, so a sender whose local clock is off neither ages out
            // early nor outlives its lifetime.
            let updatedAt = record.modificationDate ?? record["modifiedAt"] as? Date ?? .distantPast
            return .device(OtherDevice(
                id: id, name: name, kind: kind, updatedAt: updatedAt, tabs: tabs,
                isLegacy: OtherDevice.isPreFixDeviceRecordName(id)))
        default:
            return nil
        }
    }

    /// The record's system fields (identity and change tag), archived for the next save.
    static func encodeSystemFields(_ record: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    static func decodeSystemFields(_ data: Data) -> CKRecord? {
        guard let coder = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        coder.requiresSecureCoding = true
        defer { coder.finishDecoding() }
        return CKRecord(coder: coder)
    }
}
