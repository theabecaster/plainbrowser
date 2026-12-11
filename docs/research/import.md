# Import from another browser

Researched 2026-12-03 for the `import` lane. Sources are Apple's documentation and the iOS 27.2
SDK headers; formats of the other browsers are their documented export files.

## Bottom line

Plain imports favorites, history and the reading list from Safari's export, any browser's
bookmark file (HTML) and Chrome's Takeout history, from Settings > Import from Another Browser.
Where Plain has the browser entitlement (the TestFlight app) the system's own import sheet
(BrowserKit) comes first: it lists the other browsers on the device and "from files". Passwords
are out of scope: the Passwords app moves them.

## Safari's export

Apple, "Importing data exported from Safari" (SafariServices documentation):

- iOS and iPadOS: Settings > Apps > Safari > Export Browsing Data; macOS: File > Export. A ZIP.
- `Bookmarks.html` in the Netscape bookmark format; the Reading List is a sub-folder with the
  identifier `com.apple.ReadingList`. `Passwords.csv` and `PaymentCards.json` (Plain never reads
  the CSV; the cards file is recognized and dropped).
- Per Safari profile, a history JSON and an extensions JSON; extra profiles add the profile's
  name to the file name. **The names are localized** (`History.json` in en_US), so Plain
  recognizes files by content: JSON `metadata.data_type`, HTML by the bookmark-file doctype.
- History: `{metadata: {browser_name, browser_version, data_type, export_time_usec,
  schema_version}, history: [{url, title?, time_usec, destination_url?, destination_time_usec?,
  source_url?, source_time_usec?, visits_count, latest_visit_was_load_failure?,
  latest_visit_was_http_get?}]}`; one entry per address, with each redirect hop as its own entry.
- `SFSafariSettings.openExportBrowsingDataSettings()` (iOS 26) opens that export from another app.

## The system's import: BrowserKit (iOS 26.4)

Apple, "Transferring browsing data to another browser" (BrowserKit), and the SDK's
`BEBrowserDataImportManager.h` and `BEBrowserData.h`:

- `BEBrowserDataImportManager(scene:)`, `requestImport(for: BEImportMetadata(supportForImportFromFiles:))`
  shows the system sheet: a source browser and the kinds of data, or files
  (`BEImportOptions.importFromFiles`: the app runs its own picker).
- Otherwise the system opens the source browser to export, then launches the importer with the
  activity `BEBrowserDataImportManager.userActivityType` and a token
  (`importTokenUserInfoKey`); `importBrowserData(token:)` streams `BEBrowserDataBookmark` (a tree
  by identifier and parent; no toolbar flag, no order field), `BEBrowserDataHistoryVisit` (latest
  visit, count, load success, redirect source and destination), `BEBrowserDataReadingListItem`
  (title, url, last visit) and `BEBrowserDataExtension`.
- The app lists `BEBrowserDataExchangeImportActivity` in `NSUserActivityTypes` and must meet the
  default-browser criteria. Plain lists import only; it has no export, and listing one would put
  Plain in other browsers' sheets with nothing behind it.
- Not testable in the simulator: a device pass item for the owner (docs/polish-backlog.md).

## Other browsers

- Chrome (Bookmark Manager > Export), Edge (Favorites > Export), Firefox (Library > Import and
  Backup > Export Bookmarks to HTML), Arc, Brave and Orion write the same Netscape bookmark file.
  The toolbar folder carries `PERSONAL_TOOLBAR_FOLDER="true"`; links carry `ADD_DATE` in seconds.
- Chrome's history comes only through Google Takeout: `BrowserHistory.json`,
  `{"Browser History": [{title, url, time_usec, page_transition, client_id, favicon_url}]}`, one
  entry per visit. Firefox's own JSON backup and `places.sqlite` are not supported (its HTML export
  covers bookmarks).

## How Plain maps it

- **Bookmarks become favorites, flattened** (Plain has no bookmark folders, docs/research/bookmarks.md):
  the toolbar's first, then the rest in file order, after the user's own; at most 5,000 per import.
  Safari's Reading List folder goes to the reading list.
- **History keeps its dates and weight:** a Safari page becomes one visit at its latest date that
  stands for its visit count (`historyVisit.count`), weighed by that count up to 30 in frecency, so a
  site visited daily ranks like one; a Takeout visit is a visit. Redirect hops, pages whose only visit
  failed, and anything older than the year Plain keeps are left out.
- **Never doubled:** favorites by address (an empty path is "/"), the reading list by address (a
  saved page keeps its state), history by one imported row per address that only a newer export
  replaces, and Takeout visits by their moment. Importing the same file twice adds nothing.
- Only web pages (`http`, `https`); titles cleaned and cut at 1,000 characters.
