import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_interactions.dart';
import 'app_ui.dart';
import 'book_identity.dart';
import 'book_source_badge.dart';
import 'catalog.dart';
import 'continue_reading_state.dart';
import 'lan_reading_sync.dart';
import 'library_state.dart';
import 'offline_repository.dart';
import 'pages.dart' show ReaderLoaderPage;

class _FallbackContinueEntry {
  _FallbackContinueEntry({required this.state, required this.repository});

  final LibraryState state;
  final NovelRepository repository;
  final Set<VoidCallback> listeners = {};
  ContinueReadingState? continueState;
  int refCount = 0;
  bool loading = false;
  bool disposed = false;

  void notify() {
    for (final listener in List.of(listeners)) {
      listener();
    }
  }
}

final _fallbackEntries = Expando<List<_FallbackContinueEntry>>(
  'continue-reading-fallback',
);

/// Compact archive card surfacing the latest local or LAN-synced reading target.
class ContinueReadingCard extends StatefulWidget {
  const ContinueReadingCard({
    super.key,
    required this.state,
    required this.repository,
    this.continueState,
    this.onOpen,
    this.margin,
    this.fromCache = false,
  });

  final LibraryState state;
  final NovelRepository repository;
  final ContinueReadingState? continueState;
  final void Function(ContinueReadingTarget)? onOpen;
  final EdgeInsetsGeometry? margin;
  final bool fromCache;

  @override
  State<ContinueReadingCard> createState() => _ContinueReadingCardState();
}

class _ContinueReadingCardState extends State<ContinueReadingCard> {
  ContinueReadingState? _scopeContinueState;
  _FallbackContinueEntry? _fallbackEntry;

  ContinueReadingState? get _activeState =>
      widget.continueState ??
      _scopeContinueState ??
      _fallbackEntry?.continueState;

  void _onFallbackReady() {
    if (mounted) setState(() {});
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scopeContinueState =
        ContinueReadingScope.maybeOf(context) ??
        LanSyncScope.maybeOf(context)?.continueState;
    _resolveContinueState();
  }

  @override
  void didUpdateWidget(ContinueReadingCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    _resolveContinueState();
  }

  void _releaseFallback() {
    final entry = _fallbackEntry;
    if (entry == null) return;
    _fallbackEntry = null;
    entry.listeners.remove(_onFallbackReady);
    entry.refCount--;
    if (entry.refCount <= 0) {
      entry.disposed = true;
      entry.continueState?.dispose();
      entry.continueState = null;
      final list = _fallbackEntries[entry.state];
      list?.remove(entry);
    }
  }

  void _resolveContinueState() {
    if (widget.continueState != null || _scopeContinueState != null) {
      _releaseFallback();
      return;
    }
    var entry = _fallbackEntry;
    if (entry != null &&
        identical(entry.state, widget.state) &&
        identical(entry.repository, widget.repository)) {
      return;
    }
    _releaseFallback();
    final entries = _fallbackEntries[widget.state] ??= [];
    for (final existing in entries) {
      if (identical(existing.repository, widget.repository) &&
          !existing.disposed) {
        entry = existing;
        break;
      }
    }
    if (entry == null) {
      entry = _FallbackContinueEntry(
        state: widget.state,
        repository: widget.repository,
      );
      entries.add(entry);
    }
    entry.refCount++;
    entry.listeners.add(_onFallbackReady);
    _fallbackEntry = entry;
    if (entry.continueState == null && !entry.loading) {
      unawaited(_initFallback(entry));
    }
  }

  Future<void> _initFallback(_FallbackContinueEntry entry) async {
    entry.loading = true;
    try {
      final preferences = await SharedPreferences.getInstance();
      if (entry.disposed || entry.refCount <= 0) return;
      final repo = entry.repository;
      entry.continueState ??= ContinueReadingState(
        state: entry.state,
        preferences: preferences,
        books: repo is OfflineNovelRepository ? repo.local : null,
        cache: repo is OfflineNovelRepository ? repo.cache : null,
      );
      entry.notify();
    } catch (_) {
      // Leave card empty if local preferences cannot be opened.
    } finally {
      entry.loading = false;
    }
  }

  @override
  void dispose() {
    _releaseFallback();
    super.dispose();
  }

  void _open(ContinueReadingTarget target) {
    final active = _activeState;
    final liveNotice = active?.liveNotice;
    if (liveNotice != null &&
        liveNotice.book.id == target.book.id &&
        target.updatedAt >= liveNotice.position.updatedAt) {
      active!.dismissLiveNotice();
    }
    if (widget.onOpen case final onOpen?) {
      onOpen(target);
      return;
    }
    unawaited(
      pushNovelPage<void>(
        context,
        ReaderLoaderPage(
          novel: target.book,
          state: widget.state,
          repository: widget.repository,
          fromCache: widget.fromCache,
        ),
        reduceMotion: widget.state.reduceMotion,
        slot: ('continue-reading', target.book.id),
      ),
    );
  }

  String _progressText(ContinueReadingTarget target) {
    final chapter = target.chapterLabel.trim();
    final percent = target.percent;
    if (chapter.isEmpty && percent == null) return '';
    if (chapter.isEmpty) return '$percent%';
    if (percent == null) return chapter;
    return '$chapter · $percent%';
  }

  @override
  Widget build(BuildContext context) {
    final active = _activeState;
    final offline = widget.repository is OfflineNovelRepository
        ? widget.repository as OfflineNovelRepository
        : null;
    return AnimatedBuilder(
      animation: Listenable.merge([
        widget.state.historyChanges,
        ?active,
        ?offline?.local,
        ?offline?.cache,
      ]),
      builder: (context, _) {
        if (active == null) return const SizedBox.shrink();
        final target = active.currentTarget();
        if (target == null) return const SizedBox.shrink();

        final peer = target.peerName?.trim();
        final hasPeer = peer != null && peer.isNotEmpty;
        final codeText =
            '${ArchiveDesign.fileCode(target.book.id)} · ${hasPeer ? '来自 $peer' : 'RESUME'}';
        final progress = _progressText(target);
        final scheme = Theme.of(context).colorScheme;

        final cover = Stack(
          children: [
            Semantics(
              label: target.book.title,
              image: true,
              child: NovelCover(
                target.book,
                width: 46,
                height: 64,
                heroTag: CoverHeroTag(this, target.book.id),
              ),
            ),
            if (isLocalBook(target.book.id))
              const Positioned(
                top: 3,
                right: 3,
                child: BookSourceBadge('本地'),
              ),
          ],
        );

        final code = ArchiveCode(
          codeText,
          color: hasPeer ? scheme.primary : null,
        );
        final title = AppText(
          target.book.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            fontSize: 15,
            height: 1.35,
            fontWeight: FontWeight.w600,
          ),
        );
        final progressWidget = progress.isEmpty
            ? null
            : AppText(
                progress,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  height: 1.4,
                  color: scheme.onSurfaceVariant,
                ),
              );
        final openButton = GlassTextButton(
          key: const ValueKey('continue-reading-open'),
          compact: true,
          onPressed: () => _open(target),
          child: const AppText('继续阅读'),
        );
        final dismissButton = GlassIconButton(
          key: const ValueKey('continue-reading-dismiss'),
          icon: CupertinoIcons.xmark,
          label: '收起继续阅读',
          onPressed: () => unawaited(active.dismissCard()),
        );

        final card = ContentPanel(
          key: const ValueKey('continue-reading-card'),
          padding: const EdgeInsets.all(12),
          onTap: () => _open(target),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final scaledFont = MediaQuery.textScalerOf(context).scale(14);
              final singleRow = constraints.maxWidth >= 310 && scaledFont <= 18;
              if (singleRow) {
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    cover,
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          code,
                          const SizedBox(height: 4),
                          title,
                          if (progressWidget != null) ...[
                            const SizedBox(height: 4),
                            progressWidget,
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    openButton,
                    const SizedBox(width: 6),
                    dismissButton,
                  ],
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      cover,
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [code, const SizedBox(height: 4), title],
                        ),
                      ),
                      const SizedBox(width: 6),
                      dismissButton,
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      if (progressWidget != null)
                        Expanded(child: progressWidget)
                      else
                        const Spacer(),
                      const SizedBox(width: 8),
                      openButton,
                    ],
                  ),
                ],
              );
            },
          ),
        );

        if (widget.margin case final margin?) {
          return Padding(padding: margin, child: card);
        }
        return card;
      },
    );
  }
}
