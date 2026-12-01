import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'catalog.dart';
import 'library_state.dart';
import 'local_books.dart';
import 'offline_cache.dart';

/// Live notification surfaced when a paired LAN peer has meaningfully newer progress.
class LanSyncNotice {
  const LanSyncNotice({
    required this.book,
    required this.position,
    required this.peerName,
    this.chapterTitle = '',
  });

  final Novel book;
  final ReadingPosition position;
  final String peerName;
  final String chapterTitle;
}

/// Persisted provenance recording which remote peer supplied the latest synced position.
class LanRemoteProvenance {
  const LanRemoteProvenance({
    required this.peerName,
    required this.chapterTitle,
    required this.updatedAt,
  });

  final String peerName;
  final String chapterTitle;
  final int updatedAt;

  Map<String, Object?> toJson() => {
    'peerName': peerName,
    if (chapterTitle.isNotEmpty) 'chapterTitle': chapterTitle,
    'updatedAt': updatedAt,
  };

  static LanRemoteProvenance? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final peerName = raw['peerName'];
    final updatedAt = raw['updatedAt'];
    if (peerName is! String || updatedAt is! int || updatedAt < 0) {
      return null;
    }
    final normalizedPeer = peerName.trim();
    if (normalizedPeer.isEmpty) return null;
    final chapterTitle = raw['chapterTitle'];
    return LanRemoteProvenance(
      peerName: normalizedPeer,
      chapterTitle: chapterTitle is String ? chapterTitle.trim() : '',
      updatedAt: updatedAt,
    );
  }
}

/// Resolved book and progress snapshot for the inline continue-reading surface.
class ContinueReadingTarget {
  const ContinueReadingTarget({
    required this.book,
    required this.position,
    this.peerName,
    required this.chapterLabel,
    this.percent,
    required this.updatedAt,
  });

  final Novel book;
  final ReadingPosition? position;
  final String? peerName;
  final String chapterLabel;
  final int? percent;
  final int updatedAt;
}

/// Owns persisted LAN resume provenance, inline card dismissal, and live sync notices.
class ContinueReadingState extends ChangeNotifier {
  ContinueReadingState({
    required this.state,
    required this.preferences,
    this.books,
    this.cache,
  }) {
    _loadPersisted();
  }

  static const String resumeMetaKey = 'lanReading.resumeMeta.v1';
  static const String dismissedKey = 'continueReading.dismissed.v1';
  static const int _maxPersistedProvenance = 200;

  final LibraryState state;
  final SharedPreferences preferences;
  final LocalBookStore? books;
  final OfflineCacheStore? cache;

  final Map<int, LanRemoteProvenance> _provenance = {};
  final Map<int, int> _dismissedNoticeAt = {};
  ({int bookId, int updatedAt})? _dismissed;
  LanSyncNotice? _liveNotice;
  bool _disposed = false;
  Future<void> _writes = Future<void>.value();

  LanSyncNotice? get liveNotice => _liveNotice;

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  void _loadPersisted() {
    final rawMeta = preferences.get(resumeMetaKey);
    if (rawMeta is String && rawMeta.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawMeta);
        if (decoded is Map) {
          for (final entry in decoded.entries) {
            final id = int.tryParse(entry.key.toString());
            if (id == null || id <= 0) continue;
            final item = LanRemoteProvenance.fromJson(entry.value);
            if (item != null) {
              _provenance[id] = item;
            }
          }
        }
      } catch (_) {
        // Ignore corrupted provenance metadata rather than breaking startup.
      }
    }

    final rawDismissed = preferences.get(dismissedKey);
    if (rawDismissed is String && rawDismissed.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawDismissed);
        if (decoded is Map) {
          final bookId = decoded['bookId'];
          final updatedAt = decoded['updatedAt'];
          if (bookId is int &&
              bookId > 0 &&
              updatedAt is int &&
              updatedAt >= 0) {
            _dismissed = (bookId: bookId, updatedAt: updatedAt);
          }
        }
      } catch (_) {
        // Ignore corrupted dismissal state.
      }
    }
  }

  /// Filters clock drift and small same-chapter scroll jitter from sync banners.
  static bool isMeaningfulAdvance({
    required ReadingPosition incoming,
    ReadingPosition? current,
    Duration clockDriftTolerance = const Duration(seconds: 5),
  }) {
    if (current == null) return true;
    if (incoming.updatedAt <=
        current.updatedAt + clockDriftTolerance.inMilliseconds) {
      return false;
    }
    return incoming.chapter != current.chapter ||
        (incoming.fraction - current.fraction).abs() >= 0.01;
  }

  ContinueReadingTarget? currentTarget() {
    final id = state.readingHistoryIds.firstOrNull;
    if (id == null) return null;

    final book =
        books?.book(id) ?? cache?.book(id)?.novel ?? state.cachedNovel(id);
    if (book == null) return null;

    final position = state.positionFor(id);
    final updatedAt = state.lastReadAt(id);

    if (_dismissed case final dismissed?
        when dismissed.bookId == id && dismissed.updatedAt == updatedAt) {
      return null;
    }

    final provenance = _provenance[id];
    final remote = provenance != null && provenance.updatedAt >= updatedAt
        ? provenance
        : null;
    final peerName = remote != null && remote.peerName.isNotEmpty
        ? remote.peerName
        : null;

    final chapterLabel = _resolveChapterLabel(book, position, remote);
    final int? percent;
    if (position != null &&
        position.fraction.isFinite &&
        (position.fraction > 0 ||
            book.chapterCount > 0 ||
            book.chapters.isNotEmpty)) {
      percent = (position.fraction * 100).round().clamp(0, 100);
    } else {
      percent = null;
    }

    return ContinueReadingTarget(
      book: book,
      position: position,
      peerName: peerName,
      chapterLabel: chapterLabel,
      percent: percent,
      updatedAt: updatedAt,
    );
  }

  String _resolveChapterLabel(
    Novel book,
    ReadingPosition? position,
    LanRemoteProvenance? remote,
  ) {
    if (book.chapters.isNotEmpty) {
      final chapter = position != null
          ? state.chapterForPosition(book, position)
          : state.chapterForNovel(book);
      if (chapter != null && chapter >= 0 && chapter < book.chapters.length) {
        final title = book.chapters[chapter].title.trim();
        return title.isNotEmpty ? title : '第 ${chapter + 1} 章';
      }
    }
    if (remote != null && remote.chapterTitle.isNotEmpty) {
      return remote.chapterTitle;
    }
    if (position != null && position.chapter >= 0) {
      return '第 ${position.chapter + 1} 章';
    }
    return '';
  }

  String _noticeChapterTitle(
    Novel book,
    ReadingPosition position,
    Map<int, String> chapterTitles,
  ) {
    final supplied = (chapterTitles[book.id] ?? '').trim();
    if (supplied.isNotEmpty) return supplied;
    if (position.chapter >= 0 && position.chapter < book.chapters.length) {
      return book.chapters[position.chapter].title.trim();
    }
    return '';
  }

  LanSyncNotice? _pickNotice({
    required List<LanMergedEntry> merged,
    required List<LanSkippedActiveReader> activeReaders,
    required String peerName,
    required Map<int, String> chapterTitles,
    Duration clockDriftTolerance = const Duration(seconds: 5),
  }) {
    LanSyncNotice? best;

    void consider(Novel book, ReadingPosition incoming, ReadingPosition? prev) {
      if (book.id <= 0) return;
      if (!isMeaningfulAdvance(
        incoming: incoming,
        current: prev,
        clockDriftTolerance: clockDriftTolerance,
      )) {
        return;
      }
      if ((_dismissedNoticeAt[book.id] ?? -1) >= incoming.updatedAt) return;
      if (best == null || incoming.updatedAt > best!.position.updatedAt) {
        best = LanSyncNotice(
          book: book,
          position: incoming,
          peerName: peerName,
          chapterTitle: _noticeChapterTitle(book, incoming, chapterTitles),
        );
      }
    }

    for (final skipped in activeReaders) {
      consider(skipped.book, skipped.incoming, skipped.current);
    }
    if (best != null) return best;

    for (final entry in merged) {
      consider(entry.book, entry.position, entry.previous);
    }
    return best;
  }

  Future<void> recordRemoteUpdates({
    required List<LanMergedEntry> merged,
    required List<LanSkippedActiveReader> activeReaders,
    required String peerName,
    Map<int, String> chapterTitles = const {},
    Duration clockDriftTolerance = const Duration(seconds: 5),
    bool showNotice = true,
  }) async {
    final normalizedPeer = peerName.trim();
    if (normalizedPeer.isEmpty) return;

    var provenanceChanged = false;
    var dismissedChanged = false;
    var noticeChanged = false;

    for (final entry in merged) {
      final id = entry.book.id;
      if (id <= 0) continue;
      final incoming = entry.position;
      final chapterTitle = (chapterTitles[id] ?? '').trim();
      final existing = _provenance[id];
      final effectiveTitle =
          chapterTitle.isEmpty &&
              existing != null &&
              existing.updatedAt == incoming.updatedAt
          ? existing.chapterTitle
          : chapterTitle;
      if (existing == null || incoming.updatedAt >= existing.updatedAt) {
        if (existing == null ||
            existing.peerName != normalizedPeer ||
            existing.chapterTitle != effectiveTitle ||
            existing.updatedAt != incoming.updatedAt) {
          _provenance[id] = LanRemoteProvenance(
            peerName: normalizedPeer,
            chapterTitle: effectiveTitle,
            updatedAt: incoming.updatedAt,
          );
          provenanceChanged = true;
        }
      }
      if (_dismissed case final dismissed?
          when dismissed.bookId == id &&
              incoming.updatedAt > dismissed.updatedAt) {
        _dismissed = null;
        dismissedChanged = true;
      }
    }

    final candidate = showNotice
        ? _pickNotice(
            merged: merged,
            activeReaders: activeReaders,
            peerName: normalizedPeer,
            chapterTitles: chapterTitles,
            clockDriftTolerance: clockDriftTolerance,
          )
        : null;
    if (candidate != null) {
      final currentNotice = _liveNotice;
      if (currentNotice == null ||
          candidate.position.updatedAt > currentNotice.position.updatedAt ||
          (candidate.book.id != currentNotice.book.id &&
              candidate.position.updatedAt >=
                  currentNotice.position.updatedAt)) {
        _liveNotice = candidate;
        noticeChanged = true;
      }
    }

    await _commitChanges(
      provenanceChanged: provenanceChanged,
      dismissedChanged: dismissedChanged,
      noticeChanged: noticeChanged,
    );
  }

  Future<void> clearRemoteForLocalRead(int bookId, int localUpdatedAt) async {
    if (bookId <= 0) return;

    var provenanceChanged = false;
    var dismissedChanged = false;
    var noticeChanged = false;

    final existing = _provenance[bookId];
    if (existing != null && localUpdatedAt >= existing.updatedAt) {
      _provenance.remove(bookId);
      provenanceChanged = true;
    }

    if (_dismissed case final dismissed?
        when dismissed.bookId == bookId &&
            localUpdatedAt > dismissed.updatedAt) {
      _dismissed = null;
      dismissedChanged = true;
    }

    final notice = _liveNotice;
    if (notice != null &&
        notice.book.id == bookId &&
        localUpdatedAt >= notice.position.updatedAt) {
      _liveNotice = null;
      noticeChanged = true;
    }

    await _commitChanges(
      provenanceChanged: provenanceChanged,
      dismissedChanged: dismissedChanged,
      noticeChanged: noticeChanged,
    );
  }

  Future<void> _enqueueWrite(Future<void> Function() write) {
    final next = _writes.catchError((Object _) {}).then((_) => write());
    _writes = next;
    return next;
  }

  Future<void> _commitChanges({
    required bool provenanceChanged,
    required bool dismissedChanged,
    required bool noticeChanged,
  }) async {
    if (provenanceChanged || dismissedChanged) {
      await _enqueueWrite(() async {
        if (provenanceChanged) {
          await _persistProvenance();
        }
        if (dismissedChanged) {
          await _persistDismissed();
        }
      });
    }
    if ((provenanceChanged || dismissedChanged || noticeChanged) &&
        !_disposed) {
      notifyListeners();
    }
  }

  Future<void> dismissCard() async {
    final target = currentTarget();
    if (target == null) return;
    _dismissed = (bookId: target.book.id, updatedAt: target.updatedAt);
    await _enqueueWrite(_persistDismissed);
    if (!_disposed) {
      notifyListeners();
    }
  }

  Future<void> _persistDismissed() async {
    final dismissed = _dismissed;
    if (dismissed == null) {
      await preferences.remove(dismissedKey);
      return;
    }
    await preferences.setString(
      dismissedKey,
      jsonEncode({
        'bookId': dismissed.bookId,
        'updatedAt': dismissed.updatedAt,
      }),
    );
  }

  void dismissLiveNotice() {
    final notice = _liveNotice;
    if (notice == null) return;
    final previous = _dismissedNoticeAt[notice.book.id];
    if (previous == null || notice.position.updatedAt > previous) {
      _dismissedNoticeAt[notice.book.id] = notice.position.updatedAt;
    }
    _liveNotice = null;
    if (!_disposed) {
      notifyListeners();
    }
  }

  Future<void> _persistProvenance() async {
    if (_provenance.isEmpty) {
      await preferences.remove(resumeMetaKey);
      return;
    }
    if (_provenance.length > _maxPersistedProvenance) {
      final sorted = _provenance.entries.toList()
        ..sort((a, b) => b.value.updatedAt.compareTo(a.value.updatedAt));
      _provenance
        ..clear()
        ..addEntries(sorted.take(_maxPersistedProvenance));
    }
    await preferences.setString(
      resumeMetaKey,
      jsonEncode({
        for (final entry in _provenance.entries)
          '${entry.key}': entry.value.toJson(),
      }),
    );
  }
}

class ContinueReadingScope extends InheritedWidget {
  const ContinueReadingScope({
    super.key,
    required this.state,
    required super.child,
  });

  final ContinueReadingState? state;

  static ContinueReadingState? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<ContinueReadingScope>()
      ?.state;

  @override
  bool updateShouldNotify(ContinueReadingScope oldWidget) =>
      oldWidget.state != state;
}
