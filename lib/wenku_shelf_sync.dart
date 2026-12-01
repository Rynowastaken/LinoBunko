import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'catalog.dart';
import 'continue_reading_state.dart';
import 'library_state.dart';
import 'linovelib_ids.dart';
import 'network_status.dart';
import 'online_component.dart';
import 'wenku_account.dart';

class CloudShelfPlan {
  CloudShelfPlan({
    required Set<int> local,
    required Set<int> remote,
    Set<int>? lastLocal,
    Set<int>? lastCloud,
  }) {
    final added = lastLocal == null ? local : local.difference(lastLocal);
    final removed = lastLocal?.difference(local) ?? <int>{};
    target = {...remote, ...added}..removeAll(removed);
    localAdded = target.difference(local);
    localRemoved = local.intersection(lastCloud?.difference(remote) ?? {})
      ..removeAll(added);
  }
  late final Set<int> target, localAdded, localRemoved;
}

/// One owner for session-bound, two-way membership. Local imports, caches,
/// reading progress and source files are never uploaded or removed here.
class WenkuShelfSync extends ChangeNotifier with WidgetsBindingObserver {
  WenkuShelfSync({
    required this.account,
    required this.library,
    required this.preferences,
    this.network,
    this.continueState,
  });
  final WenkuAccount account;
  final LibraryState library;
  final SharedPreferences preferences;
  final NetworkStatus? network;
  final ContinueReadingState? continueState;
  bool syncing = false;
  String? error;
  int? syncedAt;
  bool _disposed = false,
      _applying = false,
      _foreground = true,
      _again = false,
      _suppressBookmarkPush = false,
      _flushingBookmarks = false;
  Timer? _timer, _poll, _bookmarkDebounce;
  int? _identity;
  Set<int> _observed = {};
  Set<int>? _cloudObserved;
  final _lastPushedChapters = <int, int>{};
  final _dirtyBookmarks = <int, int>{};
  Set<int> get _local =>
      library.shelf.where((id) => id > 0 && id < 0x60000000).toSet();
  void start() {
    _observed = _local;
    for (final id in _observed) {
      if (LinovelibIds.websiteBook(id) == null) continue;
      final chapterId = library.positionFor(id)?.chapterId ?? 0;
      if (LinovelibIds.websiteChapter(chapterId) != null) {
        _lastPushedChapters[id] = chapterId;
      }
    }
    account.addListener(_accountChanged);
    library.addListener(_localChanged);
    library.historyChanges.addListener(_historyChanged);
    network?.addListener(_networkChanged);
    WidgetsBinding.instance.addObserver(this);
    _poll = Timer.periodic(const Duration(minutes: 2), (_) {
      if (_foreground) schedule();
    });
    _accountChanged();
  }

  void _accountChanged() {
    final id = account.authenticated ? account.profile?.id : null;
    if (_identity != id) {
      _identity = id;
      error = null;
      syncedAt = null;
      _cloudObserved = null;
      _dirtyBookmarks.clear();
      _lastPushedChapters.clear();
      _bookmarkDebounce?.cancel();
      _bookmarkDebounce = null;
      schedule();
    }
    final cloud = account.cloudBooks?.map((book) => book.id).toSet();
    if (cloud != null && !setEquals(cloud, _cloudObserved)) {
      _cloudObserved = cloud;
      if (!syncing && !account.busy) schedule();
    }
  }

  void _localChanged() {
    final now = _local;
    if (setEquals(now, _observed)) return;
    _observed = now;
    if (!_applying) schedule();
  }

  void _historyChanged() {
    if (_disposed || _suppressBookmarkPush) return;
    var queued = false;
    for (final id in _local) {
      if (LinovelibIds.websiteBook(id) == null) continue;
      final pos = library.positionFor(id);
      if (pos == null || LinovelibIds.websiteChapter(pos.chapterId) == null) {
        continue;
      }
      if (_lastPushedChapters[id] == pos.chapterId ||
          _dirtyBookmarks[id] == pos.chapterId) {
        continue;
      }
      _dirtyBookmarks[id] = pos.chapterId;
      queued = true;
      unawaited(continueState?.clearRemoteForLocalRead(id, pos.updatedAt));
    }
    if (!queued ||
        !_foreground ||
        !account.authenticated ||
        network?.offline == true) {
      return;
    }
    _bookmarkDebounce?.cancel();
    _bookmarkDebounce = Timer(const Duration(seconds: 4), () {
      _bookmarkDebounce = null;
      unawaited(flushBookmarkUpdates());
    });
  }

  void _networkChanged() {
    if (network?.offline != true) {
      schedule();
      if (_dirtyBookmarks.isNotEmpty) unawaited(flushBookmarkUpdates());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (_foreground) {
      schedule();
    } else if (_dirtyBookmarks.isNotEmpty) {
      _bookmarkDebounce?.cancel();
      _bookmarkDebounce = null;
      unawaited(flushBookmarkUpdates());
    }
  }

  void schedule() {
    if (_disposed) return;
    if (syncing) {
      _again = true;
      return;
    }
    _timer?.cancel();
    _timer = Timer(
      const Duration(milliseconds: 650),
      () => unawaited(synchronize()),
    );
  }

  Future<void> synchronize() async {
    if (_disposed ||
        syncing ||
        !account.authenticated ||
        account.profile == null ||
        !_foreground) {
      return;
    }
    if (network?.offline == true) {
      error = '联网后自动同步';
      notifyListeners();
      return;
    }
    if (account.busy) {
      schedule();
      return;
    }
    _timer?.cancel();
    _timer = null;
    syncing = true;
    error = null;
    notifyListeners();
    final uid = account.profile!.id, session = account.sessionRevision;
    final local = _local;
    final revisions = library.shelfRevisions;
    final key = 'wenkuShelfSync.v1.$uid';
    try {
      Set<int>? previous(String field) {
        final raw = preferences.getString(key);
        if (raw == null) return null;
        final map = jsonDecode(raw);
        if (map is! Map || map[field] is! List || map[field].length > 20000) {
          throw const FormatException('云书架同步记录有误');
        }
        return (map[field] as List)
            .whereType<int>()
            .where((id) => id > 0 && id < 0x60000000)
            .toSet();
      }

      Map<int, int> previousBookmarks() {
        final raw = preferences.getString(key);
        if (raw == null) return <int, int>{};
        try {
          final map = jsonDecode(raw);
          if (map is! Map || map['bookmarks'] is! Map) return <int, int>{};
          final result = <int, int>{};
          for (final entry in (map['bookmarks'] as Map).entries) {
            final bookId = int.tryParse('${entry.key}');
            final cid = entry.value is num ? (entry.value as num).toInt() : 0;
            if (bookId != null &&
                LinovelibIds.websiteBook(bookId) != null &&
                LinovelibIds.websiteChapter(cid) != null) {
              result[bookId] = cid;
            }
          }
          return result;
        } catch (_) {
          return <int, int>{};
        }
      }

      final result = await account.exchangeShelf(
        local: local,
        lastLocal: previous('local'),
        lastCloud: previous('cloud'),
      );
      if (_disposed ||
          session != account.sessionRevision ||
          uid != account.profile?.id) {
        return;
      }
      _applying = true;
      try {
        await library.applyCloudShelf(
          add: result.localAdded,
          remove: result.localRemoved,
          expectedRevisions: revisions,
        );
      } finally {
        _applying = false;
      }
      if (_disposed || session != account.sessionRevision) return;
      final baseline = {...local, ...result.localAdded}
        ..removeAll(result.localRemoved);
      final preSyncBookmarks = previousBookmarks();
      final updatedBookmarks = await _mergeCloudBookmarks(
        uid,
        session,
        preSyncBookmarks,
      );
      if (_disposed || session != account.sessionRevision) return;
      // Preserve any bookmark flushed concurrently while exchangeShelf ran.
      final latestBookmarks = previousBookmarks();
      for (final entry in latestBookmarks.entries) {
        if (preSyncBookmarks[entry.key] != entry.value &&
            _lastPushedChapters[entry.key] == entry.value &&
            updatedBookmarks[entry.key] == preSyncBookmarks[entry.key]) {
          updatedBookmarks[entry.key] = entry.value;
        }
      }
      if (!await preferences.setString(
        key,
        jsonEncode({
          'local': baseline.toList(),
          'cloud': result.target.toList(),
          'bookmarks': {
            for (final entry in updatedBookmarks.entries)
              '${entry.key}': entry.value,
          },
        }),
      )) {
        throw const FormatException('同步记录保存失败');
      }
      syncedAt = DateTime.now().millisecondsSinceEpoch;
      if (!setEquals(baseline, _local)) _again = true;
    } catch (failure) {
      if (!_disposed) error = WenkuAccount.describeError(failure);
    } finally {
      syncing = false;
      if (!_disposed) {
        notifyListeners();
        if (_again) {
          _again = false;
          schedule();
        }
      }
    }
  }

  Future<Map<int, int>> _mergeCloudBookmarks(
    int uid,
    int session,
    Map<int, int> lastBookmarks,
  ) async {
    final cloudBooks = account.cloudBooks ?? const <CloudBook>[];
    final nextBookmarks = Map<int, int>.from(lastBookmarks);
    final incoming = <Novel, ReadingPosition>{};
    final chapterTitles = <int, String>{};
    final baseTime = DateTime.now().millisecondsSinceEpoch;

    for (final cloudBook in cloudBooks) {
      if (_disposed || session != account.sessionRevision) {
        return nextBookmarks;
      }
      final cid = cloudBook.bookmarkChapterId;
      if (cid <= 0 ||
          LinovelibIds.websiteBook(cloudBook.id) == null ||
          LinovelibIds.websiteChapter(cid) == null ||
          !library.shelf.contains(cloudBook.id)) {
        continue;
      }
      final prevCloud = lastBookmarks[cloudBook.id];
      nextBookmarks[cloudBook.id] = cid;
      final localPos = library.positionFor(cloudBook.id);
      // Seed baseline silently on first discovery; only merge actual remote changes.
      final changedRemotely = prevCloud != null && prevCloud != cid;
      if (!changedRemotely ||
          _lastPushedChapters[cloudBook.id] == cid ||
          localPos?.chapterId == cid) {
        continue;
      }

      var novel = library.cachedNovel(cloudBook.id);
      if (novel == null) {
        novel = Novel(
          id: cloudBook.id,
          title: cloudBook.title.isNotEmpty
              ? cloudBook.title
              : '书籍 ${cloudBook.id}',
          author: '',
          genre: '轻小说',
          summary: '',
          colors: const [Color(0xFF202020), Color(0xFF333333)],
          lastUpdate: cloudBook.updated,
        );
        await library.rememberNovel(novel);
        if (_disposed || session != account.sessionRevision) {
          return nextBookmarks;
        }
      }

      final cachedIndex = novel.chapters.indexWhere((c) => c.id == cid);
      final targetBook = cachedIndex >= 0 || novel.chapters.isEmpty
          ? novel
          : Novel(
              id: novel.id,
              title: novel.title,
              author: novel.author,
              genre: novel.genre,
              summary: novel.summary,
              colors: novel.colors,
              lastUpdate: novel.lastUpdate,
            );
      final minTime = (localPos?.updatedAt ?? 0) + 1;
      final updatedAt = baseTime >= minTime ? baseTime : minTime;
      incoming[targetBook] = ReadingPosition(
        chapter: cachedIndex >= 0 ? cachedIndex : 0,
        chapterId: cid,
        offset: 0,
        fraction: 0,
        fontSize: library.readerFontSizeFor(cloudBook.id),
        width: localPos?.width ?? 0,
        updatedAt: updatedAt,
        paragraphIndex: 0,
      );
      if (cloudBook.bookmarkChapter.isNotEmpty) {
        chapterTitles[cloudBook.id] = cloudBook.bookmarkChapter;
      }
      _lastPushedChapters[cloudBook.id] = cid;
      _dirtyBookmarks.remove(cloudBook.id);
    }

    if (incoming.isNotEmpty) {
      _suppressBookmarkPush = true;
      try {
        final report = await library.mergeLanPositionsDetailed(incoming);
        if (_disposed || session != account.sessionRevision) {
          return nextBookmarks;
        }
        await continueState?.recordRemoteUpdates(
          merged: report.merged,
          activeReaders: report.activeReaders,
          peerName: '云书签',
          chapterTitles: chapterTitles,
          clockDriftTolerance: Duration.zero,
          showNotice: false,
        );
      } finally {
        _suppressBookmarkPush = false;
      }
    }
    return nextBookmarks;
  }

  /// Pushes queued shelved Linovelib chapter updates to cloud bookcase bookmarks.
  Future<void> flushBookmarkUpdates() async {
    if (_disposed ||
        _flushingBookmarks ||
        _dirtyBookmarks.isEmpty ||
        !account.authenticated ||
        account.profile == null ||
        network?.offline == true) {
      return;
    }
    _flushingBookmarks = true;
    final uid = account.profile!.id;
    final session = account.sessionRevision;
    final pending = Map<int, int>.from(_dirtyBookmarks);
    final persisted = <int, int>{};
    try {
      for (final entry in pending.entries) {
        if (_disposed ||
            session != account.sessionRevision ||
            !account.authenticated ||
            network?.offline == true) {
          break;
        }
        final bookId = entry.key;
        final chapterId = entry.value;
        if (!library.shelf.contains(bookId) ||
            LinovelibIds.websiteBook(bookId) == null ||
            LinovelibIds.websiteChapter(chapterId) == null) {
          _dirtyBookmarks.remove(bookId);
          continue;
        }
        try {
          await account.saveCloudBookmark(bookId: bookId, chapterId: chapterId);
          if (_disposed || session != account.sessionRevision) break;
          _lastPushedChapters[bookId] = chapterId;
          persisted[bookId] = chapterId;
          if (_dirtyBookmarks[bookId] == chapterId) {
            _dirtyBookmarks.remove(bookId);
          }
        } catch (err) {
          if (err is OnlineAuthenticationRequired) break;
        }
      }
      if (persisted.isNotEmpty &&
          !_disposed &&
          session == account.sessionRevision) {
        final key = 'wenkuShelfSync.v1.$uid';
        final raw = preferences.getString(key);
        Map<String, dynamic> stored = {};
        if (raw != null) {
          try {
            final decoded = jsonDecode(raw);
            if (decoded is Map) stored = Map<String, dynamic>.from(decoded);
          } catch (_) {}
        }
        final existingBookmarks = <String, int>{};
        if (stored['bookmarks'] is Map) {
          for (final e in (stored['bookmarks'] as Map).entries) {
            if (e.value is num) {
              existingBookmarks['${e.key}'] = (e.value as num).toInt();
            }
          }
        }
        for (final e in persisted.entries) {
          existingBookmarks['${e.key}'] = e.value;
        }
        stored['bookmarks'] = existingBookmarks;
        await preferences.setString(key, jsonEncode(stored));
      }
    } finally {
      _flushingBookmarks = false;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _poll?.cancel();
    _bookmarkDebounce?.cancel();
    account.removeListener(_accountChanged);
    library.removeListener(_localChanged);
    library.historyChanges.removeListener(_historyChanged);
    network?.removeListener(_networkChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}
