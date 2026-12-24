# Localization

Plain speaks English and Spanish (owner, 2026-12-09: "Spanish only first, with full string-catalog
plumbing; more languages later"). This file is the how-to and the Spanish glossary. The design and
its reasons are in docs/decisions.md, "Localization: one String Catalog, Spanish first".

Status (2026-12-10): the owner approved the 40 most visible strings and the choices marked
"owner" below; the ones marked "lead" stand until the owner says otherwise. On 2026-12-22 the
branch caught up with 1.0.1 (docs/decisions.md, "Spanish brought up to 1.0.1").

## For every change that adds or changes a string

1. Write user-visible text as `String(localized: "…")`, a SwiftUI literal (`Text("…")`,
   `Button("…")`) or a `LocalizedStringResource`. Never pass a plain `String` literal to a label,
   title, menu, alert, toast or accessibility label. One whole sentence per key: numbers and names
   go in by interpolation (`"Close All \(count) Tabs"`), never by `+` or a ternary over pieces.
2. Run `scripts/l10n.py sync`. It adds the key to `Localization/Localizable.xcstrings`; give it its
   Spanish there, using the glossary below. `scripts/check.sh --lint` fails on a key without
   Spanish, a key no code uses, a format mismatch, or a visible literal outside the catalog.
3. UI tests find controls by `accessibilityIdentifier`, never by their English text. Where a test
   must read text, it uses `L("…")` from `PlainUITests/Support/UITestSupport.swift`.

More rules:

- A count is a plural: one key (`"\(count) tabs"`), with its one/other forms in the catalog for
  English and Spanish. Package tests have no catalog, so they check counts of 2 or more. Older code
  writes `count == 1 ? String(localized: "1 tab") : …`, two whole keys: fine where it stands.
- A word a view sets while it scrolls, lays out or animates is a `static let`, looked up once (iOS
  relaunches the app when its language changes).
- The Spanish app keeps the English layout, type sizes and spacing (owner, 2026-12-22). A line that
  does not fit gets a shorter natural wording first.
- The same English that needs two different Spanish words gets an explicit key with the English
  as its default: `String(localized: "pill.private", defaultValue: "Private", comment: "…")`.
- A styled part of a sentence is marked `*…*` inside the one key (`"The web, *plainly*."`); the
  Spanish marks its own word.
- A literal the scanner sees but a person never does (a log, an id, test seed data) goes in
  `Localization/not-shown.txt` with why.
- App Intents text (`IntentDescription`, `title`, `shortTitle`, display representations) is a key
  like any other. Siri phrases (`phrases:` of an `AppShortcut`) live in `Plain/AppShortcuts.xcstrings`;
  sync adds them, and their Spanish keeps every `${…}` token.
- iOS's permission prompts are in `Plain/InfoPlist.xcstrings`.
- `scripts/l10n.py export --lang es` prints every key with its English and Spanish as TSV, for
  help articles and other text that must use the app's words.

## Spanish: how Plain writes it

- One Spanish for every Spanish-speaking region (`es`), written in neutral Latin American Spanish.
- Informal "tú": "Busca o escribe un sitio", "Tus pestañas abiertas aparecen aquí".
- Written as Spanish, not word for word. Short, as the English is. Labels in sentence case
  (Spanish does not title-case: "Nueva pestaña privada", not "Nueva Pestaña Privada"), except the
  names in the "Stays in English" list.
- Gender-free about the person: no adjective or participle that agrees with the reader ("Te damos
  la bienvenida", never "Bienvenido"; "Sesión iniciada", never "Conectado").
- Apple's own Spanish (iOS 27, Latin America) wins where the system has the same thing, so Plain
  reads like Safari and Settings beside it.
- Numbers, dates and times come from the system's formatters, so they follow the region.

Source for Apple's terms: the iOS 27.0.1 (24A446) strings, language `es_419`, searched by key at
applelocalization.com (bundles named per row).

## Glossary (draft)

| English | Spanish | Source / note |
|---|---|---|
| Tab, Tabs | pestaña, Pestañas | MobileSafari |
| New Tab | Nueva pestaña | MobileSafari |
| New Private Tab | Nueva pestaña privada | MobileSafari |
| Private (the mode's word on the pill, the switcher) | Privada (pill), Privadas (switcher side) | Plain: agrees with "pestaña" |
| Private Browsing | Navegación privada | MobileSafari |
| Private Browsing is Locked | La navegación privada está bloqueada | MobileSafari |
| Leave Private | Salir de privada | lead, 2026-12-10 |
| Close Tab | Cerrar pestaña | MobileSafari |
| Close All 5 Tabs | Cerrar las 5 pestañas | MobileSafari (plural rule) |
| Close Other Tabs | Cerrar las otras pestañas | MobileSafari |
| Reopen Closed Tab | Reabrir pestaña cerrada | Plain |
| Archive, Archived Tabs, Archive Tabs | Archivo, Pestañas archivadas, Archivar pestañas | Mail: "Archivar" |
| Favorites, Favorite, Add to Favorites | Favoritos, Favorito, Agregar a Favoritos | MobileSafariUI |
| Bookmarks | Marcadores | MobileSafariUI |
| Reading List | Lista de lectura | owner, 2026-12-10 (chosen over Apple's es_419 "Lecturas") |
| Read Later, Saved | Leer después, Guardado | Plain |
| Reader, Show Reader | Lector, Mostrar lector | MobileSafari |
| History | Historial | MobileSafariUI |
| Downloads | Descargas | MobileSafari |
| Settings | Configuración | Preferences (Spain's iOS says "Ajustes"; Spain gets the Latin American wording: lead, 2026-12-10) |
| Done | Listo | UIKit |
| Cancel, OK | Cancelar, OK | UIKit, Preferences |
| Not Now, Continue, Skip, Next | Ahora no, Continuar, Omitir, Siguiente | Safari, UIKit |
| Try Again | Reintentar | system-wide |
| Share, Copy Link, Copied | Compartir, Copiar enlace, Copiado | MobileSafari |
| Back, Forward, More | Atrás, Adelante, Más | UIKit |
| Reload, Stop | Volver a cargar, Detener | MobileSafariUI |
| Find, Find on Page | Buscar, Buscar en la página | Plain |
| Search Engine | Buscador | MobileSafari |
| Translate, Translated, Show Original | Traducir, Traducida, Mostrar original | UIKit, Safari |
| Summarize, Summary | Resumir, Resumen | MobileSafariUI |
| Listen to Page | Escuchar página | Safari says "Escuchar lectura de la página"; shorter for the tile |
| Appearance, Page Appearance | Aspecto, Aspecto de las páginas | Preferences |
| Site Settings | Configuración del sitio | Plain |
| Hide Distracting Items | Ocultar elementos | shorter than MobileSafari's "Ocultar distracciones", which the menu breaks with a hyphen |
| Privacy Report, trackers | Informe de privacidad, rastreadores | SafariServices |
| Not Secure | No seguro | MobileSafari |
| Pop-ups | Ventanas emergentes | Safari settings |
| Cookie banners | avisos de cookies | Plain |
| AutoFill | Autorrelleno | MobileSafari |
| Clear History and Data | Borrar historial y datos | MobileSafari |
| Profile, Profiles | Perfil, Perfiles | MobileSafari |
| Sidebar, Show Sidebar | barra lateral, Mostrar barra lateral | UIKit |
| Side Pane, Swap Panes | panel lateral, Intercambiar paneles | Plain |
| Default browser | navegador predeterminado | Default Apps settings |
| Home Screen | pantalla de inicio | Home Screen settings |
| Messages | Mensajes | Messages |
| Site Comments, Comments | Comentarios del sitio, Comentarios | Plain |
| Passport | Passport | owner, 2026-12-10: a product name, never translated |
| Username | Nombre de usuario | system-wide |
| Friends, Add Friends, Friend Requests | amigos, Agregar amigos, Solicitudes de amistad | owner, 2026-12-10 |
| People Nearby | Personas cerca | Plain |
| Sign In, Sign Out | Iniciar sesión, Cerrar sesión | system-wide |
| Reply, Edit, Edited, Undo Send | Responder, Editar, Editado, Deshacer envío | UIKit; Plain |
| Hide, Unhide, Show All, Hide Again, Hide Media | Ocultar, Dejar de ocultar, Mostrar todo, Volver a ocultar, Ocultar archivos | Plain ("Mostrar todo": MobileSafari) |
| Hidden message | Mensaje oculto | Plain |
| Mute, Block, Report, Delete | Silenciar, Bloquear, Reportar, Eliminar | system-wide |
| Turn On, Turn Off | Activar, Desactivar | system-wide |
| Start Fresh | Empezar de cero | Plain |
| Browse for Me | Navega por mí | lead, 2026-12-10 |
| App icon names Dawn, Night, Coral, Paper | Amanecer, Noche, Coral, Papel | lead, 2026-12-10 |
| Tagline "The web, *plainly*." | La web, *sin más*. | owner, 2026-12-10 (picked over "tal cual" and "sin rodeos") |
| Pin, Unpin | Anclar, Desanclar | Messages (es_419) |
| Post View | Vista de publicación | Plain |
| Split Tabs, Close Split | Dividir pestañas, Cerrar división | Plain |
| Report (noun) | reporte | Plain: matches "Reportar" |
| Search or enter address (the address bar's placeholder) | Busca o escribe un sitio | owner, 2026-12-11 (fits the SE's bar; "una dirección" was cut) |
| AI Answers (Plain Team chat switch), Answers with AI (its header label) | Respuestas de IA, Responde con IA | spanish lane, 2026-12-11: controls are translated like every other; to confirm at the team-friend-design merge |
| Pop-ups row value Allowed / Blocked | Permitidas / Bloqueadas | Plain: agrees with "ventanas emergentes" |
| Countdown; I'm in, Late, Can't | Cuenta atrás; Voy, Tarde, No puedo | docs/help and the countdown lane; someone else's answer: Va, Tarde, No puede |
| Nudge (a countdown's reminder) | Dar un toque | Plain, 2026-12-22 |
| Packages, tracking number, carrier | Paquetes, número de rastreo, paquetería | docs/research/tracking-codes.md §7.7 (owner: never "código") |
| Notices, Appeal | Avisos, Apelar / apelación | Plain, 2026-12-10 |
| Dictation stopped | Dictado detenido | owner |
| Speech recognition | Reconocimiento de voz | Apple |
| Browser App (the row in iOS Settings) | Navegador | Apple, iOS 27.2 es_419 (DefaultAppsSettingsUI, "Browser App"); Spain's Spanish says "App de navegación" |
| Plain's AI; Automatic answers | la IA de Plain; Respuestas automáticas | owner; never a provider's name |

## Legal pages

The privacy policy and terms have a Spanish courtesy translation; the English version governs, and
each Spanish page says so at the top (owner, 2026-12-10). A Spanish user's links open the Spanish
page. Change the English page, change the Spanish one in the same change: the lint compares a hash
of the English page recorded beside the Spanish one.

- Files: `server/internal/web/privacy.es.md` and `terms.es.md`, beside the English copies of
  `docs/privacy.md` and `docs/terms.md`. `legal-es.sha256` holds the sha256 of each English file the
  Spanish follows; after updating the Spanish, run `shasum -a 256 privacy.md terms.md` there and
  replace those lines.
- Serving: `/privacy?lang=es` and `/terms?lang=es` serve Spanish; any other `lang` serves English.
  The app adds `?lang=es` when its own language is Spanish (`FixedChoices.legalURL`).
  `/site?lang=es` serves Spanish too, and `/support?lang=es` has its line about `/site` in Spanish
  (owner, 2026-12-24); their words are in `web.go`.
- Approval: the owner approved the Spanish text on 2026-12-10, and the later sentences on
  2026-12-24. legal-es.sha256 records the sha256 of each Spanish file, and the lint fails when
  one changes. A new English
  sentence gets its Spanish at merge; the lead shows the owner only the new Spanish sentences,
  beside their English, and the new hashes go in with that approval's date.
- Words: the app's own terms (Reportar, Comentarios del sitio, Passport, nombre de usuario). A ban is
  "expulsión", so it stays apart from "suspender" (suspend). The first drafts and every departure
  from a literal translation are in the lane's proof folder (`build/spanish-proof/legal/`).

## Stays in English

Plain, Passport (owner, 2026-12-10), iPhone, iPad, iPhone Duo, Face ID, Touch ID, Optic ID, iCloud, Apple Intelligence, Siri,
Wi-Fi, and site and app names. The system's own controls (Continue with Apple, the share sheet,
the keyboard, iOS's permission prompts) are the system's and already Spanish.
