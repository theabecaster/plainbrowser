import BrowserCore
import Foundation
import GRDB

/// Table names and migrations. Migrations are append-only: never edit one that has shipped,
/// add a new one instead.
enum Schema {
    static let historyVisit = "historyVisit"
    static let historyPlace = "historyPlace"
    static let historySearch = "historySearch"
    static let historyRanked = "historyRanked"
    static let historyRankedContent = "historyRankedContent"
    static let historyLead = "historyLead"
    static let favorite = "favorite"
    static let tab = "tab"
    static let favicon = "favicon"
    static let setting = "setting"
    static let inputHistory = "inputHistory"
    static let tabWindow = "tabWindow"
    static let closedTab = "closedTab"
    static let tabSearch = "tabSearch"
    static let sitePermission = "sitePermission"
    static let siteContentMode = "siteContentMode"
    static let blockingAllowList = "blockingAllowList"
    static let sitePageZoom = "sitePageZoom"
    static let darkPagesOff = "darkPagesOff"
    static let sitePageAppearance = "sitePageAppearance"
    static let cookieBannersOff = "cookieBannersOff"
    static let siteHiddenItems = "siteHiddenItems"
    static let readingListItem = "readingListItem"
    static let readingListCopy = "readingListCopy"
    static let readingListSearch = "readingListSearch"
    static let profile = "profile"
    static let downloadEntry = "downloadEntry"
    static let trackerBlock = "trackerBlock"
    static let syncOutbox = "syncOutbox"
    static let syncRecord = "syncRecord"
    static let syncLoser = "syncLoser"
    static let syncExcluded = "syncExcluded"
    static let syncHistoryClear = "syncHistoryClear"
    static let syncDevice = "syncDevice"
    static let syncState = "syncState"
}
