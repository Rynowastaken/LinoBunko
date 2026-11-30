# Intuitive Cross-Device Sync & Continue Reading Design

## Problem & Goals

Today, paired-device LAN sync works reliably for discovery and encryption, but resuming reading across phone and tablet feels opaque:

1. **Delayed & missed pushes**: `LanReadingSync` currently subscribes only to bookmarks and shelf organization (`state.bookmarkChanges`, `state.organization`), not reading progress (`state.historyChanges`), so page turns and reader exits wait up to 15 seconds (or get cut off when backgrounding).
2. **Unshelved online books are dropped**: `_knownBooks()` only resolves books already on the receiving device's shelf, local library, or reading history. Online books started on only one device are silently skipped during background `/sync`.
3. **Invisible sync merges**: `LibraryState.mergeLanPositions` silently writes newer progress without storing which paired device sent it or notifying the user. Meanwhile, `LanHandoffMonitor` only fires for manual `在其他设备上续读` handoffs.
4. **No visible "Continue Reading" entry**: On launch or return to Shelf / Discovery, there is no inline card showing where you left off (locally or from another paired device) unless you turn on full-screen `openRecentOnLaunch` auto-open.

The goal is an effortless "pick up right where you left off" loop across both LAN sync and cold app launches, matching LinoBunko's archive-paper & frosted-glass visual design (`ArchiveDesign`, `ContentPanel`, `GlassTextButton`, `LanHandoffMonitor`) with no noisy helper copy.

---

## Architecture & Component Boundaries

### 1. Visual Surfaces (`ContinueReadingCard` + Extended `LanHandoffMonitor`)

#### Inline Continue Reading Card
A dedicated, self-contained widget (`ContinueReadingCard`, e.g. in `lib/continue_reading_card.dart`) placed directly **below the 3D bookshelf carousel (`ArchiveFileCarousel`)** on both **Shelf (`ShelfPage`)** and **Discovery (`DiscoverPage`)** when a resumable book exists:

- **Visual structure**:
  - Container: `ContentPanel` (`colorScheme.surface`, hairline `dividerColor` border, `ArchiveDesign.panelRadius`, subtle press scale).
  - Left: `NovelCover` (`ArchiveDesign.coverRadius`) with optional `BookSourceBadge` for local books and `CoverHeroTag`.
  - Center:
    - Micro-label via `ArchiveCode`: `<FILECODE> · RESUME` for local reads, or accented `<FILECODE> · 來自 <DeviceName>` when the latest position on record came from a paired remote device.
    - Title: book title (`FontWeight.w600`, max 1–2 lines, ellipsis).
    - Progress line: single-line chapter label + progress percentage (e.g. `第 5 章  後篇 · 42%`), falling back to chapter title stored in synced metadata if full chapters are not cached locally yet.
  - Right:
    - Primary action: compact pill (`GlassTextButton(compact: true)` labeled `繼續閱讀`) that opens the book directly into reading via `ReaderLoaderPage` (for cached/online books) or `ReaderHandoffNavigation` without opening details first.
    - Dismiss button: `GlassIconButton(CupertinoIcons.xmark, label: '收起繼續閱讀')`.
- **Responsive Phone & Tablet Placement**:
  - **Shelf (`ShelfPage`)**: Placed cleanly in `BookCollectionView.builder` immediately after the 3D `ArchiveFileCarousel` (when enabled) and above `_lowerShelfToolbar` (or right above `_lowerShelfToolbar` if the 3D shelf is disabled). Works cleanly in tablet split view (`LibraryWorkspace`) without disturbing detail panes.
  - **Discovery (`DiscoverPage`)**: Placed in the top sliver column immediately after the featured `ArchiveFileCarousel` (and before the `更多書籍` section header).
- **Visibility & Dismissal**:
  - Excludes books hidden from reading history (`readingHistoryIds` governs visibility).
  - Dismissing stores the hidden target `(bookId, updatedAt)` so restarting the app keeps it hidden, while any newer local read (`savePosition`) or newer remote sync clears the dismissal and reveals the card again.

#### Live Sync Arrival Banner (`LanHandoffMonitor`)
Extend `LanHandoffMonitor` (`lib/lan_handoff_widgets.dart`) with a unified incoming-sync notice alongside existing explicit handoffs:

- Uses the existing floating glass `ContentPanel` overlay at the top of the navigator (automatically adopting open-reader themes via `_nearbyNotice` + `ReaderAppearance` in `lib/main.dart`).
- **Priority**: Explicit manual handoffs (`LanBookHandoff.received`, `.transfer`, `.incomingError`) take priority over background sync banners.
- **Appearance**: `ArchiveIcon(CupertinoIcons.device_laptop)`, book title, concise single-line metadata `來自 <DeviceName> · 第 X 章 (42%)`, dismiss `×`, and `GlassPillButton(label: '繼續閱讀')`.
- **Action on tap**:
  - Resolves target book & position (using cached `Novel` or hydrated lightweight online snapshot via `ReaderLoaderPage` / `ReaderHandoffNavigation`).
  - If the user is already inside `ReaderPage` for that book, tapping `繼續閱讀` navigates smoothly via `ReaderHandoffNavigation.open(...)` to the synced chapter and paragraph/offset without double-pushing routes.
  - Clears the live banner once opened.

---

### 2. Sync Engine, Provenance & Online Book Support (`LanReadingSync` + `LibraryState`)

#### Immediate Debounced Push & Pre-Pause Flush
- Subscribe `LanReadingSync._observe()` to `state.historyChanges` with a short ~1.2s debounce (`_historyDebounce`), suppressing self-triggered notifications emitted inside `mergeLanPositions`.
- Track an unacknowledged local-progress dirty flag whenever local reading positions change. On `AppLifecycleState.paused`, if unacknowledged local progress exists and peers are known, attempt one bounded non-blocking flush (`<= 1.5s` HTTP timeout) before closing the server and client, preserving `_epoch` guards so late callbacks never mutate stopped state.
- App launch / foreground resume continues starting discovery & immediately calling `sync()` against remembered peers without blocking cold boot.

#### Lightweight Online Book Metadata in `/sync` (`booksMeta`)
- Extend `/sync` JSON requests & responses with two optional keys (safely ignored by older/upstream peers):
  - `deviceName`: sender's display name (`deviceName`), fallback alongside paired `peer.name`.
  - `booksMeta`: map keyed by identity (`wenku8:<id>`) for the sender's most recent online (`!isLocalBook(id)`) reading records (capped at 20 entries, bounded field lengths): `{ 'id': int, 'title': String, 'author': String, 'cover': String?, 'chapterCount': int, 'chapterTitle': String }`.
- Never includes local EPUB/TXT files (`isLocalBook` continues requiring matching local `readingIdentity` in `_knownBooks()` so untransferred local files never appear as broken resume cards).
- Receiving side validates bounds strictly (matching `OnlineBookHandoff` / `Novel.fromSnapshot` rules) and hydrates missing online books via `Novel.fromSnapshot` + `state.rememberNovel(book)` before saving their synced position.

#### Persisted Cross-Device Provenance & Active-Reader Safety
- Persist lightweight provenance records in `SharedPreferences` under `LanReadingSync` (e.g., `lanReading.resumeMeta.v1`) storing `{bookId, peerName, chapterTitle, updatedAt}` when `/sync` merges a position from a paired peer.
- When `LibraryState.savePosition` saves a newer local read for `bookId`, clear remote provenance for that book so `"來自 <Device>"` disappears once you've read further on this device.
- **Active Reader Protection (`_activeReaders`)**:
  - `LibraryState.mergeLanPositions` keeps refusing to overwrite `_positions[bookId]` underneath an open `ReaderPage` (`_activeReaders.containsKey(bookId)`).
  - Instead, `LanReadingSync` detects when an incoming synced position for that book is meaningfully ahead (`_isMeaningfulAdvance`) even while `_activeReaders.containsKey(bookId)`, stores the pending target on the live sync notice, and pops the `LanHandoffMonitor` banner (`來自 <Device> · 第 X 章 — 繼續閱讀`). If the user accepts, it opens/jumps cleanly; if dismissed or ignored, the local reader remains undisturbed.

#### Banner Noise-Filtering Thresholds
To avoid spurious banners on minor timestamp drift:
- Only trigger the live sync banner when:
  1. `incoming.updatedAt > current.updatedAt + 5000` **AND** (`incoming.chapter != current.chapter` OR `(incoming.fraction - current.fraction).abs() >= 0.01`), OR no prior local position existed on this device; AND
  2. The user hasn't already dismissed the banner for `(bookId, incoming.updatedAt)` in the current session.

---

## Startup (`openRecentOnLaunch`) Interaction

- Do not delay startup for LAN discovery; `openRecentOnLaunch` launches immediately from local history.
- If `LanReadingSync` connects right afterward and pulls newer progress from a paired device for either the opened book or a different recent book, the extended `LanHandoffMonitor` surfaces the live `繼續閱讀` banner cleanly above the reader so the user can jump in with one tap.

---

## Verification Plan

1. **Unit Tests (`test/`)**:
   - `LanReadingSync`: debounced push on `historyChanges`, no self-echo loop after `mergeLanPositions`, optional `booksMeta` hydration + invalid-payload rejection for online books, local-book exclusion when missing locally, pre-pause bounded flush & `_epoch` cancellation safety, `_activeReaders` routing incoming position to live banner without mutating open position, noise-filter threshold & session dismiss memory.
   - Continue-reading provenance & dismissal: persistence across restart, clearing `"來自 <Device>"` on newer local `savePosition`, `ContinueReadingCard` dismissal + auto-reappear on newer local/remote read, and exclusion of hidden history entries.
2. **Widget Tests (`test/`)**:
   - Placement of `ContinueReadingCard` directly beneath `ArchiveFileCarousel` on `ShelfPage` and `DiscoverPage`, showing local vs synced provenance, one-tap resume routing, and dismiss button.
   - `LanHandoffMonitor` rendering live sync notices with priority below explicit handoffs, dismiss action, and one-tap jump (`ReaderHandoffNavigation` + fallback `ReaderLoaderPage`).
3. **Static & Live Verification**:
   - Run `dart analyze`, `python3 tools/check_public_source.py --revision HEAD`, and `flutter test` after implementation.
   - Visually inspect on the Android emulator across phone and tablet layouts before cutting any build.
