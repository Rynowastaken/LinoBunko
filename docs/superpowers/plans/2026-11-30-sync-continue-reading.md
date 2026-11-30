# Cross-Device Sync & Continue Reading Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make LAN cross-device sync fast, self-explanatory, and effortless to resume by adding real-time `historyChanges` pushes, online-book snapshot sync metadata, a native archive-styled Continue Reading card under the 3D bookshelf, and extended `LanHandoffMonitor` sync banners.

**Architecture:** `LibraryState` exposes structured LAN merge outcomes (including active-reader skips and unhydrated online snapshots), a dedicated `ContinueReadingState` persists per-book remote provenance (`peerName`, `chapterTitle`, `updatedAt`) and card dismissals, and `LanReadingSync` pushes debounced local progress changes with bounded pre-pause flushes and optional `booksMeta` payloads while emitting noise-filtered `LanSyncNotice` updates. On the UI layer, `ContinueReadingCard` renders directly under `ArchiveFileCarousel` on both `ShelfPage` and `DiscoverPage`, while `LanHandoffMonitor` displays incoming sync banners identically to explicit handoffs and routes via `ReaderHandoffNavigation` and `ReaderLoaderPage`.

**Tech Stack:** Flutter & Dart (`^3.11.3`), `shared_preferences`, `flutter_test`, `dart analyze`, `python3 tools/check_public_source.py`

**Spec:** `docs/superpowers/specs/2026-11-30-sync-continue-reading-design.md`

---

## Global Constraints

- Preserve backward compatibility with older/upstream peers: `/sync` additions (`deviceName`, `booksMeta`) must remain optional JSON fields that existing peers safely ignore.
- Never transfer or hydrate missing local EPUB/TXT books (`isLocalBook(id)`) in background `/sync`; untransferred local files require explicit `LanBookHandoff` transfer.
- Never block or delay app startup (`openRecentOnLaunch`) waiting for LAN discovery.
- Respect `<RULE[ui-copy.md]>`: no unrequested subtitles, helper lines, or explanatory captions on cards/banners.
- Reuse LinoBunko archive primitives (`ArchiveDesign`, `ContentPanel`, `ArchiveCode`, `NovelCover`, `GlassTextButton`, `GlassPillButton`, `GlassIconButton`).
- Every new non-test file under `lib/` or `docs/` must be listed alphabetically in `tools/public-source-files.txt`, and `python3 tools/check_public_source.py --revision HEAD` must pass on every commit.
- Build/check environment on this machine uses JDK 17 (`$HOME/jdk17`) and Flutter SDK (`$HOME/flutter/bin`).
- Tests live under gitignored `/test/` (`test/*.dart`); run with `$HOME/flutter/bin/flutter test`.

---

## Review Focus

1. Malformed or unsafe `booksMeta` from a peer (local book IDs smuggled in `booksMeta`, non-HTTP/HTTPS cover scheme like `file://` or `javascript:`, oversized title/author/chapterTitle, or out-of-range `chapterCount`) — pinned by validation tests in Task 3.
2. Ping-pong sync echo loop when `mergeLanPositions` calls `_historyChanged()` — pinned by loop-suppression test in Task 3.
3. Late HTTP response resolving after `AppLifecycleState.paused` / `stop()` increments `_epoch` during pre-pause flush — pinned by lifecycle cancellation test in Task 3.
4. Minor clock drift or same-chapter scroll jitter (`<= 5000ms` and `< 1%` progress) repeatedly surfacing the live sync banner — pinned by noise-filter threshold tests in Task 3.
5. Empty `chapters` / zero `chapterCount` on unhydrated online snapshots causing dropped sync merges or `NaN` / `RangeError` in progress labels — pinned by Task 1, Task 2, and Task 5 tests.

---

## File Structure

- **Create `lib/continue_reading_state.dart`**: `LanSyncNotice`, `ContinueReadingTarget`, and `ContinueReadingState` owning persisted remote provenance (`lanReading.resumeMeta.v1`), persisted dismissal (`continueReading.dismissed.v1`), noise filtering, local-read provenance clearing, and target resolution.
- **Create `lib/continue_reading_card.dart`**: `ContinueReadingCard` widget built with `ContentPanel`, `NovelCover`, `ArchiveCode`, single-line chapter/progress via `AppText`, `GlassTextButton(compact: true)`, and `GlassIconButton(CupertinoIcons.xmark)`.
- **Modify `lib/library_state.dart`**: Add `LanMergeReport` / `mergeLanPositionsWithReport`, support unhydrated online snapshots (`!isLocalBook(id) && chapters.isEmpty`), report skipped active-reader entries without overwriting them, and reveal hidden reading history on newer remote merges.
- **Modify `lib/lan_reading_sync.dart`**: Track unacknowledged local progress, subscribe to `state.historyChanges` (1.2s debounce + merge loop suppression), execute bounded pre-pause flush (`<= 1.5s`), send/validate optional `deviceName` + `booksMeta` (`<= 20` online books), and update `continueState` / `syncNotice`.
- **Modify `lib/lan_handoff_widgets.dart`**: Update `LanHandoffMonitor` to render incoming `LanSyncNotice` from `LanReadingSync` using the existing frosted `ContentPanel` + `GlassPillButton` layout, prioritized below explicit `LanBookHandoff` notices.
- **Modify `lib/main.dart`**: Pass `_lanSync` and `_continueSyncedBook` callback to `LanHandoffMonitor`.
- **Modify `lib/pages.dart`**: Place `ContinueReadingCard` directly beneath `ArchiveFileCarousel` on `ShelfPage` and `DiscoverPage`, wired cleanly to `openDetail` / `ReaderLoaderPage` / `ReaderHandoffNavigation`.
- **Modify `tools/public-source-files.txt`**: Register `lib/continue_reading_card.dart`, `lib/continue_reading_state.dart`, and this plan file.

---

### Task 1: Structured LAN Merge Reporting & Unhydrated Online Snapshot Support

**Files:**
- Modify: `lib/library_state.dart:705-740`
- Test: `test/library_state_sync_test.dart`

**Interfaces:**
- Produces:
  - `class LanMergedEntry { final Novel book; final ReadingPosition position; final ReadingPosition? previous; const LanMergedEntry(this.book, this.position, this.previous); }`
  - `class LanSkippedActiveReader { final Novel book; final ReadingPosition incoming; final ReadingPosition? current; const LanSkippedActiveReader(this.book, this.incoming, this.current); }`
  - `class LanMergeReport { final List<LanMergedEntry> merged; final List<LanSkippedActiveReader> activeReaders; const LanMergeReport({this.merged = const [], this.activeReaders = const []}); }`
  - `Future<LanMergeReport> mergeLanPositionsDetailed(Map<Novel, ReadingPosition> incoming)`
  - Preserves existing `Future<int> mergeLanPositions(Map<Novel, ReadingPosition> incoming)` delegating to `mergeLanPositionsDetailed`.

- [ ] **Step 1: Write the failing test in `test/library_state_sync_test.dart`**

```dart
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wenku8_flutter/catalog.dart';
import 'package:wenku8_flutter/library_state.dart';
import 'package:wenku8_flutter/local_books.dart';

Novel _onlineStub(int id, {int chapterCount = 10, List<NovelChapter> chapters = const []}) =>
    Novel(
      id: id,
      title: 'Book $id',
      author: 'Author',
      genre: 'LightNovel',
      summary: '',
      colors: const [Color(0xFF202020), Color(0xFF404040)],
      chapterCount: chapterCount,
      chapters: chapters,
    );

ReadingPosition _pos({int chapter = 3, int chapterId = 9003, double fraction = 0.42, int updatedAt = 2000}) =>
    ReadingPosition(
      chapter: chapter,
      chapterId: chapterId,
      offset: 120,
      fraction: fraction,
      fontSize: 18,
      width: 360,
      updatedAt: updatedAt,
    );

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('merges unhydrated online snapshot, skips & reports active reader, and ignores empty local snapshot', () async {
    final prefs = await SharedPreferences.getInstance();
    final state = await LibraryState.load(prefs);

    final onlineStub = _onlineStub(0x20000000 + 5370, chapterCount: 12);
    final activeBook = _onlineStub(
      1001,
      chapters: const [
        NovelChapter('C1', '', id: 101),
        NovelChapter('C2', '', id: 102),
        NovelChapter('C3', '', id: 103),
      ],
    );
    final localStub = _onlineStub(localBookIdStart + 1, chapters: const []);

    await state.savePosition(novel: activeBook, chapter: 0, offset: 0, maximum: 100, width: 360);
    await state.removeFromReadingHistory(onlineStub.id);
    final release = state.holdReadingPosition(activeBook.id);
    addTearDown(release);

    final report = await state.mergeLanPositionsDetailed({
      onlineStub: _pos(chapter: 3, chapterId: 55003, updatedAt: DateTime.now().millisecondsSinceEpoch + 5000),
      activeBook: _pos(chapter: 2, chapterId: 103, fraction: 0.75, updatedAt: DateTime.now().millisecondsSinceEpoch + 5000),
      localStub: _pos(chapter: 0, chapterId: 1, updatedAt: DateTime.now().millisecondsSinceEpoch + 5000),
    });

    expect(report.merged.map((e) => e.book.id), [onlineStub.id]);
    expect(state.positionFor(onlineStub.id)?.chapter, 3);
    expect(state.readingHistoryIds, contains(onlineStub.id));
    expect(report.activeReaders.map((e) => e.book.id), [activeBook.id]);
    expect(state.positionFor(activeBook.id)?.chapter, 0);
    expect(state.positionFor(localStub.id), isNull);
  });
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `PATH="$HOME/flutter/bin:$PATH" flutter test test/library_state_sync_test.dart`
Expected: FAIL with undefined method `mergeLanPositionsDetailed`.

- [ ] **Step 3: Implement `LanMergedEntry`, `LanSkippedActiveReader`, `LanMergeReport`, and `mergeLanPositionsDetailed` in `lib/library_state.dart`**

Update `lib/library_state.dart` near line 705:
- Define `LanMergedEntry`, `LanSkippedActiveReader`, `LanMergeReport`.
- When `_activeReaders.containsKey(book.id)` and `position.updatedAt > (_positions[book.id]?.updatedAt ?? -1)`, validate chapter (or accept unhydrated online snapshot `book.chapters.isEmpty && !isLocalBook(book.id) && position.chapter >= 0 && (book.chapterCount <= 0 || position.chapter < book.chapterCount)`) and record `LanSkippedActiveReader(book, normalized, _positions[book.id])` without mutating `_positions[book.id]`.
- For non-active books where `position.updatedAt > (_positions[book.id]?.updatedAt ?? -1)`:
  - Resolve `chapter` via `chapterForPosition(book, position)`; if `null` and `!isLocalBook(book.id) && book.chapters.isEmpty && position.chapter >= 0 && (book.chapterCount <= 0 || position.chapter < book.chapterCount)`, keep `position.chapter` and `position.chapterId`.
  - If `chapter` is still `null`, skip.
  - Otherwise capture `previous = _positions[book.id]`, remove from `_hiddenHistory` if present, persist `reading_position_${book.id}` + `chapter_${book.id}` + `reading_history_hidden` (if revealed), update `_positions[book.id]`, `_chapters[book.id]`, `_known[book.id] ??= book`, append `LanMergedEntry(book, nextPosition, previous)`.
- Keep `Future<int> mergeLanPositions(Map<Novel, ReadingPosition> incoming)` returning `(await mergeLanPositionsDetailed(incoming)).merged.length`.

- [ ] **Step 4: Run test to verify it passes**

Run: `PATH="$HOME/flutter/bin:$PATH" flutter test test/library_state_sync_test.dart`
Expected: PASS (1 test passed).

- [ ] **Step 5: Commit**

```bash
git add lib/library_state.dart
git -c user.name="Rynowastaken" -c user.email="256385152+Rynowastaken@users.noreply.github.com" commit -m "feat: add detailed LAN merge reporting and unhydrated online position support"
```

---

### Task 2: Persisted Continue-Reading Provenance & Target State

**Files:**
- Create: `lib/continue_reading_state.dart`
- Modify: `tools/public-source-files.txt`
- Test: `test/continue_reading_state_test.dart`

**Interfaces:**
- Produces in `lib/continue_reading_state.dart`:
  - `class LanSyncNotice { final Novel book; final ReadingPosition position; final String peerName; final String chapterTitle; const LanSyncNotice({required this.book, required this.position, required this.peerName, this.chapterTitle = ''}); }`
  - `class LanRemoteProvenance { final String peerName; final String chapterTitle; final int updatedAt; const LanRemoteProvenance({required this.peerName, required this.chapterTitle, required this.updatedAt}); }`
  - `class ContinueReadingTarget { final Novel book; final ReadingPosition? position; final String? peerName; final String chapterLabel; final int? percent; final int updatedAt; const ContinueReadingTarget({required this.book, required this.position, this.peerName, required this.chapterLabel, this.percent, required this.updatedAt}); }`
  - `class ContinueReadingState extends ChangeNotifier`:
    - Keys: `'lanReading.resumeMeta.v1'`, `'continueReading.dismissed.v1'`
    - `ContinueReadingState({required LibraryState state, required SharedPreferences preferences, LocalBookStore? books, OfflineCache? cache})`
    - `LanSyncNotice? get liveNotice`
    - `ContinueReadingTarget? currentTarget()`
    - `Future<void> recordRemoteUpdates({required List<LanMergedEntry> merged, required List<LanSkippedActiveReader> activeReaders, required String peerName, Map<int, String> chapterTitles = const {}})`
    - `Future<void> clearRemoteForLocalRead(int bookId, int localUpdatedAt)`
    - `Future<void> dismissCard()`
    - `void dismissLiveNotice()`
    - `static bool isMeaningfulAdvance({required ReadingPosition incoming, ReadingPosition? current})`

- [ ] **Step 1: Write the failing test in `test/continue_reading_state_test.dart`**

```dart
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wenku8_flutter/catalog.dart';
import 'package:wenku8_flutter/continue_reading_state.dart';
import 'package:wenku8_flutter/library_state.dart';

Novel _book(int id, {String title = 'Test Novel', int count = 10}) => Novel(
  id: id,
  title: title,
  author: 'Author',
  genre: 'LN',
  summary: '',
  colors: const [Color(0xFF202020), Color(0xFF404040)],
  chapterCount: count,
);

ReadingPosition _pos(int chapter, double fraction, int updatedAt) => ReadingPosition(
  chapter: chapter,
  chapterId: 100 + chapter,
  offset: 0,
  fraction: fraction,
  fontSize: 18,
  width: 360,
  updatedAt: updatedAt,
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('persists remote provenance across reload, clears on newer local read, handles zero chapters and dismiss', () async {
    final prefs = await SharedPreferences.getInstance();
    final state = await LibraryState.load(prefs);
    final book = _book(0x20000010, count: 0);
    await state.rememberNovel(book);
    final pos1 = _pos(4, 0.42, 10000);
    await state.mergeLanPositionsDetailed({book: pos1});

    final continue1 = ContinueReadingState(state: state, preferences: prefs);
    await continue1.recordRemoteUpdates(
      merged: [LanMergedEntry(book, pos1, _pos(3, 0.20, 4000))],
      activeReaders: const [],
      peerName: 'Xiaomi Pad 6',
      chapterTitles: {book.id: '第5章 後篇'},
    );

    expect(continue1.liveNotice?.peerName, 'Xiaomi Pad 6');
    expect(continue1.currentTarget()?.peerName, 'Xiaomi Pad 6');
    expect(continue1.currentTarget()?.chapterLabel, '第5章 後篇');
    expect(continue1.currentTarget()?.percent, 42);

    // Survives reload
    final continue2 = ContinueReadingState(state: state, preferences: prefs);
    expect(continue2.currentTarget()?.peerName, 'Xiaomi Pad 6');

    // Dismiss persists across reload until newer read arrives
    await continue2.dismissCard();
    expect(continue2.currentTarget(), isNull);
    final continue3 = ContinueReadingState(state: state, preferences: prefs);
    expect(continue3.currentTarget(), isNull);

    // Newer local read re-surfaces without remote peer badge
    final bookWithChapters = book.withChapters(List.generate(6, (i) => NovelChapter('Ch ${i + 1}', '', id: 100 + i)));
    await state.savePosition(novel: bookWithChapters, chapter: 5, offset: 50, maximum: 100, width: 360);
    await continue3.clearRemoteForLocalRead(book.id, state.positionFor(book.id)!.updatedAt);
    final targetAfterLocal = continue3.currentTarget();
    expect(targetAfterLocal, isNotNull);
    expect(targetAfterLocal!.peerName, isNull);
    expect(targetAfterLocal.chapterLabel, 'Ch 6');

    // Hiding reading history removes target immediately
    await state.removeFromReadingHistory(book.id);
    expect(continue3.currentTarget(), isNull);
  });
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `PATH="$HOME/flutter/bin:$PATH" flutter test test/continue_reading_state_test.dart`
Expected: FAIL with missing `package:wenku8_flutter/continue_reading_state.dart`.

- [ ] **Step 3: Implement `lib/continue_reading_state.dart` and add it to `tools/public-source-files.txt`**

Implement `ContinueReadingState`:
- Decode `lanReading.resumeMeta.v1` and `continueReading.dismissed.v1` safely on construction (ignoring malformed entries).
- Resolve `currentTarget()` from `state.readingHistoryIds.firstOrNull`:
  - Resolve `book` from `books?.book(id) ?? cache?.book(id)?.novel ?? state.cachedNovel(id)`. If `null`, return `null`.
  - Read `position = state.positionFor(id)`. Read `updatedAt = state.lastReadAt(id)`.
  - If dismissed target matches `(id, updatedAt)`, return `null`.
  - Look up `LanRemoteProvenance?` for `id`; only expose `peerName` if `provenance.updatedAt >= updatedAt`.
  - Author all UI labels in Simplified Chinese (`'来自 ...'`, `'继续阅读'`, `'正在准备续读'`) so `AppText` + OpenCC automatically converts to `zh-TW`/`zh-HK` matching the rest of the app.
  - Build `chapterLabel`: if `book.chapters` contains `position?.chapter` (or `state.chapterForNovel(book)`), use that chapter's title (fallback `'第 ${chapter + 1} 章'`); else if `provenance?.chapterTitle.isNotEmpty == true`, use that; else if `position != null`, use `'第 ${position.chapter + 1} 章'`; else `''`.
  - Build `percent`: if `position != null && (position.fraction > 0 || book.chapterCount > 0 || book.chapters.isNotEmpty)`, `(position.fraction * 100).round().clamp(0, 100)`.
- `isMeaningfulAdvance`: returns `true` if `current == null`, OR `incoming.updatedAt > current.updatedAt + 5000 && (incoming.chapter != current.chapter || (incoming.fraction - current.fraction).abs() >= 0.01)`.
- Add `lib/continue_reading_state.dart` in alphabetical order in `tools/public-source-files.txt`.

- [ ] **Step 4: Run test to verify it passes**

Run: `PATH="$HOME/flutter/bin:$PATH" flutter test test/continue_reading_state_test.dart`
Expected: PASS (1 test passed).

- [ ] **Step 5: Commit**

```bash
git add lib/continue_reading_state.dart tools/public-source-files.txt
git -c user.name="Rynowastaken" -c user.email="256385152+Rynowastaken@users.noreply.github.com" commit -m "feat: add persisted continue reading provenance and target controller"
```

---

### Task 3: Fast `historyChanges` Sync, Optional `booksMeta`, Pre-Pause Flush & Live Banner Logic in `LanReadingSync`

**Files:**
- Modify: `lib/lan_reading_sync.dart:270-360,460-540,950-1165`
- Test: `test/lan_reading_sync_resume_test.dart`

**Interfaces:**
- Consumes: `LibraryState.mergeLanPositionsDetailed` (Task 1), `ContinueReadingState` (Task 2)
- Produces on `LanReadingSync`:
  - `late final ContinueReadingState continueState;`
  - `LanSyncNotice? get syncNotice => continueState.liveNotice;`
  - `void dismissSyncNotice() => continueState.dismissLiveNotice();`
  - Optional `/sync` JSON fields emitted on request/response: `'deviceName': deviceName`, `'booksMeta': Map<String, Map<String, Object?>>`

- [ ] **Step 1: Write the failing test in `test/lan_reading_sync_resume_test.dart`**

Write real HTTP loopback tests (`address: InternetAddress.loopbackIPv4, port: 0` using two paired `LanReadingSync` instances + `LanPairingStore` in-memory mock):
1. `pushes reading position updates quickly on historyChanges without ping-pong echo`:
   - Pair Alice and Bob on loopback (`LanReadingSync`).
   - Alice saves a newer position on an online book not cached/shelved on Bob; verify within 2s (no manual `sync()` or waiting 15s) Bob receives both the `Novel` snapshot via `booksMeta`, persists position + `"來自 Alice"` provenance, sets `bob.syncNotice`, and does NOT bounce-push back to Alice when `mergeLanPositionsDetailed` emits `historyChanges`.
2. `rejects invalid or malicious booksMeta entries safely`:
   - Test `_decodeOnlineBooksMeta` / `/sync` handling with local ID (`localBookIdStart + 1`), `file:///etc/passwd` / `javascript:alert(1)` cover URLs, blank title, oversized title (> 512 chars), and `chapterCount: 999999` — verify all invalid entries are dropped while valid entries in the same map still sync cleanly.
3. `noise filter ignores micro-drift and active reader receives live banner without overwriting page`:
   - Bob holds `holdReadingPosition(bookId)` at chapter 1 (`updatedAt: T`).
   - Alice sends `(chapter 1, fraction: +0.002, T + 2000)` -> suppressed from `syncNotice`.
   - Alice sends `(chapter 2, fraction: 0.15, T + 8000)` -> Bob keeps open chapter 1 untouched AND surfaces `bob.syncNotice` at chapter 2.
4. `pre-pause flush completes safely and late response after stop() is ignored`:
   - Alice saves new position and triggers `didChangeAppLifecycleState(AppLifecycleState.paused)` -> Bob receives update within bounded flush, and Alice stops cleanly with no uncaught async errors if Bob responds slowly after `stop()`.

- [ ] **Step 2: Run test to verify it fails**

Run: `PATH="$HOME/flutter/bin:$PATH" flutter test test/lan_reading_sync_resume_test.dart`
Expected: FAIL with missing `continueState` / `syncNotice` on `LanReadingSync`.

- [ ] **Step 3: Implement `historyChanges` subscription, `booksMeta`, pre-pause flush, and `continueState` integration in `lib/lan_reading_sync.dart`**

Key edits in `lib/lan_reading_sync.dart`:
- Initialize `late final continueState = ContinueReadingState(state: state, preferences: preferences, books: books);` in constructor and relay its notifications / dispose it in `dispose()`.
- Track `_mergingHistory` bool and `_lastLocalRevision` / `_unflushedPosition` flag:
  - Subscribe `state.historyChanges.addListener(_historyChanged)` inside `_observe()`, remove in `dispose()`.
  - `_historyChanged()`: if `_mergingHistory`, ignore (prevents merge echo!). Determine latest local `id = state.readingHistoryIds.firstOrNull`; if newer than last acknowledged remote update, call `unawaited(continueState.clearRemoteForLocalRead(id, state.lastReadAt(id)))`. Schedule a 1200ms `_historyDebounce` timer to call `sync()`.
- Extract `_booksMetaPayload()` for up to 20 most recent online IDs (`!isLocalBook(id)`): validate string lengths, include `'id'`, `'title'`, `'author'`, optional `cover` (only `http`/`https`), `'colors'`, `'chapterCount'`, and `'chapterTitle'` for current `position.chapter`.
- Extract `_decodeBooksMeta(Object? raw, {required Map<int, String> chapterTitles})` enforcing `!isLocalBook(id)`, `id > 0 && id <= 0x0fffffff`? Wait: online book IDs can be `wenku8` (`< localBookIdStart`) OR `linovelib` (`0x20000000..0x2fffffff`), so check `id > 0 && !isLocalBook(id)`! Wait — verify `book_identity.dart` first so our ID check matches `isLocalBook` accurately! (Check `isLocalBook` range before coding; any `!isLocalBook(id) && id > 0` matches both `wenku8` and `linovelib`!) Also enforce `title.trim().isNotEmpty`, `title.length <= 512`, `author.length <= 256`, `chapterCount.clamp(0, 100000)`, and `cover` only accepted when `Uri.tryParse` has scheme `http` or `https`.
- In `_merge(Object? raw, {Object? rawMeta, required String peerName})`:
  - Hydrate valid online snapshots missing from `known`, pass into `state.mergeLanPositionsDetailed(updates)` under `try { _mergingHistory = true; ... } finally { _mergingHistory = false; }`, remember new snapshots (`state.rememberNovel`), and call `continueState.recordRemoteUpdates(...)`.
- In `didChangeAppLifecycleState(AppLifecycleState.paused)`:
  - If unacknowledged local progress exists and `peers.isNotEmpty` and `_client != null`, run `_flushBeforePause()` with a `Future.any([sync(), Future.delayed(const Duration(milliseconds: 1500))])` guard before `stop()`.

- [ ] **Step 4: Run test to verify it passes**

Run: `PATH="$HOME/flutter/bin:$PATH" flutter test test/lan_reading_sync_resume_test.dart`
Expected: PASS (4 tests passed).

- [ ] **Step 5: Commit**

```bash
git add lib/lan_reading_sync.dart
git -c user.name="Rynowastaken" -c user.email="256385152+Rynowastaken@users.noreply.github.com" commit -m "feat: push reading history changes and online metadata in LAN sync"
```

---

### Task 4: Extend `LanHandoffMonitor` & Main Wiring for Live Sync Banners

**Files:**
- Modify: `lib/lan_handoff_widgets.dart:234-416`
- Modify: `lib/main.dart:532-575,745-752`
- Test: `test/lan_handoff_monitor_sync_test.dart`

**Interfaces:**
- Consumes: `LanSyncNotice`, `LanReadingSync.syncNotice`, `LanReadingSync.dismissSyncNotice()`, `ReaderHandoffNavigation.open(...)`
- Modifies `LanHandoffMonitor`:
  - Add optional `this.syncNoticeListenable`, `this.syncNoticeBuilder`, `this.onContinueSync`, `this.onDismissSync` (or pass `LanReadingSync? sync` + `Future<void> Function(LanSyncNotice)? onContinueSync`). Passing `LanSyncNotice? Function()? syncNotice` + `Listenable? syncListenable` + callbacks keeps `LanHandoffMonitor` cleanly decoupled and easy to test.
  - Simpler signature: `LanHandoffMonitor({ ..., this.sync, this.onContinueSync })` listening to `Listenable.merge([handoff, sync])`.

- [ ] **Step 1: Write the failing widget test in `test/lan_handoff_monitor_sync_test.dart`**

Write widget tests verifying:
1. When `handoff.received == null` and `sync.syncNotice != null`, `LanHandoffMonitor` renders `ValueKey('sync-notice-banner')`, displays book title, `"來自 <Device> · 第5章 (42%)"`, and `ValueKey('handoff-continue-reading')`.
2. Tapping `繼續閱讀` invokes `onContinueSync(notice)`.
3. Tapping close icon dismisses the banner (`sync.syncNotice` becomes `null`).
4. Explicit `LanBookHandoff.received` takes priority over `sync.syncNotice` when both are non-null.

- [ ] **Step 2: Run test to verify it fails**

Run: `PATH="$HOME/flutter/bin:$PATH" flutter test test/lan_handoff_monitor_sync_test.dart`
Expected: FAIL with missing `sync` / `onContinueSync` parameters on `LanHandoffMonitor`.

- [ ] **Step 3: Update `LanHandoffMonitor` (`lib/lan_handoff_widgets.dart`) and wire `_continueSyncedBook` in `lib/main.dart`**

- In `lib/lan_handoff_widgets.dart`:
  - Add optional `final LanReadingSync? sync;` and `final Future<void> Function(LanSyncNotice)? onContinueSync;`.
  - Listen to `Listenable.merge([?widget.handoff, ?widget.sync])`.
  - When `transfer == null && failure == null && receipt == null`, read `syncNotice = widget.sync?.syncNotice`.
  - Render `syncNotice` using the exact same `ContentPanel`, `ArchiveIcon(CupertinoIcons.device_laptop, size: 19)`, close `GlassIconButton`, subtitle `'来自 ${syncNotice.peerName} · $chapterText$percentText'`, and `GlassPillButton(key: ValueKey('handoff-continue-reading'), label: _opening ? '正在准备续读' : '继续阅读')`.
- In `lib/main.dart`:
  - Pass `sync: _lanSync` and `onContinueSync: _continueSyncedBook` to `LanHandoffMonitor`.
  - Implement `_continueSyncedBook(LanSyncNotice notice)` using `_navigator.currentState?.overlay?.context`, `await state.rememberNovel(notice.book)`, and `_readerHandoff.open(bookId: notice.book.id, position: notice.position, reuseCurrentReader: true, page: ReaderLoaderPage(novel: notice.book, state: state, repository: repository), reduceMotion: state.reduceMotion)`, then `_lanSync?.dismissSyncNotice()`.

- [ ] **Step 4: Run test to verify it passes**

Run: `PATH="$HOME/flutter/bin:$PATH" flutter test test/lan_handoff_monitor_sync_test.dart`
Expected: PASS (4 tests passed).

- [ ] **Step 5: Commit**

```bash
git add lib/lan_handoff_widgets.dart lib/main.dart
git -c user.name="Rynowastaken" -c user.email="256385152+Rynowastaken@users.noreply.github.com" commit -m "feat: surface live LAN sync banners in LanHandoffMonitor"
```

---

### Task 5: Native Archive `ContinueReadingCard` Under 3D Bookshelf + Discovery/Shelf Integration

**Files:**
- Create: `lib/continue_reading_card.dart`
- Modify: `lib/pages.dart:1214-1245,2430-2542`
- Modify: `tools/public-source-files.txt`
- Test: `test/continue_reading_card_widget_test.dart`

**Interfaces:**
- Consumes: `ContinueReadingState`, `LanSyncScope`, `ReaderLoaderPage`, `NovelCover`, `ContentPanel`, `ArchiveCode`, `GlassTextButton`, `GlassIconButton`
- Produces:
  - `class ContinueReadingCard extends StatefulWidget`: listens to `state.historyChanges` and optional `LanSyncScope.maybeOf(context)?.continueState` (lazily instantiating a fallback `ContinueReadingState` from `SharedPreferences.getInstance()` only when `LanSyncScope` is absent), renders `const SizedBox.shrink()` when `target == null`, otherwise renders archive `ContentPanel` with `ValueKey('continue-reading-card')`, cover (`CoverHeroTag`), `ArchiveCode` (`<FILECODE> · RESUME` or `<FILECODE> · 来自 <Device>`), title, single-line chapter/progress, `GlassTextButton(key: ValueKey('continue-reading-open'), compact: true, child: AppText('继续阅读'))`, and `GlassIconButton(key: ValueKey('continue-reading-dismiss'), CupertinoIcons.xmark)`.

- [ ] **Step 1: Write the failing widget test in `test/continue_reading_card_widget_test.dart`**

Write widget tests verifying:
1. `ContinueReadingCard` renders `ValueKey('continue-reading-card')`, book title, `"來自 <Device>"` micro-label, and `"第5章 後篇 · 42%"` (and also handles `percent == null` / empty `chapterLabel` cleanly without errors).
2. Tapping `ValueKey('continue-reading-open')` triggers `onOpen(target)`.
3. Tapping `ValueKey('continue-reading-dismiss')` invokes dismiss and removes card until next update.
4. Placement test inside `ShelfPage` and `DiscoverPage` confirming the card appears vertically **after** `ArchiveFileCarousel` (`dy > carousel.bottom`).

- [ ] **Step 2: Run test to verify it fails**

Run: `PATH="$HOME/flutter/bin:$PATH" flutter test test/continue_reading_card_widget_test.dart`
Expected: FAIL with missing `package:wenku8_flutter/continue_reading_card.dart`.

- [ ] **Step 3: Implement `lib/continue_reading_card.dart`, integrate into `ShelfPage` & `DiscoverPage` in `lib/pages.dart`, and register in `tools/public-source-files.txt`**

- In `lib/continue_reading_card.dart`:
  - Resolve active `ContinueReadingState` (from `LanSyncScope.maybeOf(context)?.continueState`, or create/own a fallback local `ContinueReadingState` cached cleanly for users with LAN sync disabled or unavailable on platforms like desktop/web!).
  - Render compact archive `ContentPanel` matching LinoBunko typography and spacing (`padding: EdgeInsets.all(12)`, `NovelCover` `46x64` `ArchiveDesign.coverRadius`, `ArchiveCode`, `AppText(target.book.title)`, single-line progress, `GlassTextButton(compact: true)`, `GlassIconButton`).
  - Default `onResume` pushes `ReaderLoaderPage(novel: target.book, state: state, repository: repository)` (respecting `state.reduceMotion` and `slot: ('continue-reading', target.book.id)`).
- In `lib/pages.dart`:
  - **`DiscoverPage._buildContent`**: place `ContinueReadingCard` in the top sliver `Column` right after `if (featuredCount > 0) ...[ ArchiveFileCarousel(...), ]` with clean spacing (`const SizedBox(height: 16)` when present).
  - **`ShelfPage._build`**: render `ContinueReadingCard` right below the 3D shelf slot (`index == 1` Column or dedicated sliver/slot before `_lowerShelfToolbar` and after `_preview` / empty-shelf message when `previewRows > 0`, or directly above `_lowerShelfToolbar` when 3D shelf is turned off) — keep `leadingCount` / `itemCount` indices exact so every row resolves accurately!
- Register `lib/continue_reading_card.dart` and this plan in `tools/public-source-files.txt`.

- [ ] **Step 4: Run all tests, static analyzer, and public source check**

Run:
1. `PATH="$HOME/flutter/bin:$PATH" flutter test test/library_state_sync_test.dart test/continue_reading_state_test.dart test/lan_reading_sync_resume_test.dart test/lan_handoff_monitor_sync_test.dart test/continue_reading_card_widget_test.dart`
   Expected: All tests PASS.
2. `PATH="$HOME/flutter/bin:$PATH" dart analyze lib/`
   Expected: Zero errors (warnings count <= baseline; zero warnings in new/modified files).
3. Commit and run `python3 tools/check_public_source.py --revision HEAD`
   Expected: `Public source policy passed: no recognized restricted components or private artifacts.`

- [ ] **Step 5: Commit**

```bash
git add lib/continue_reading_card.dart lib/pages.dart tools/public-source-files.txt
git -c user.name="Rynowastaken" -c user.email="256385152+Rynowastaken@users.noreply.github.com" commit -m "feat: add native archive Continue Reading card under bookshelf"
```
