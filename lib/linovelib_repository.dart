import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:html/dom.dart' show Document;

import 'app_language.dart';
import 'book_search.dart';
import 'catalog.dart';
import 'linovelib_client.dart';
import 'linovelib_cse.dart';
import 'linovelib_ids.dart';
import 'linovelib_parser.dart';
import 'publication_catalog.dart';
import 'tag_catalogue.dart';

class _Cached<T> {
  const _Cached(this.value, this.at);
  final T value;
  final DateTime at;

  bool fresh(Duration ttl) => DateTime.now().difference(at) < ttl;
}

class _IndexedBook {
  const _IndexedBook(this.book, this.aliases);
  final Novel book;
  final List<String> aliases;
}

/// Read-only Linovelib source.
///
/// The app's models are shared with local reading, so this adapter translates
/// the site's numeric book/chapter ids into namespaced ids and turns chapter
/// HTML into the reader's paragraph format. No credentials are used.
class LinovelibRepository extends NovelRepository
    implements PublicationCatalog, ProgressiveTagCatalogue {
  LinovelibRepository({LinovelibClient? client})
    : _client = client ?? LinovelibClient();

  final LinovelibClient _client;
  LinovelibClient get client => _client;
  final _details = <int, _Cached<Novel>>{};
  final _missingDetails = <int, DateTime>{};
  final _chapterOrderRules = <String, Future<LinovelibChapterOrderRules?>>{};
  final _catalogues = <int, _Cached<List<NovelChapter>>>{};
  final _contents = <(int, int), _Cached<String>>{};
  final _known = <int, Novel>{};
  final _tags = <String, int>{};
  final _publicationSlugs = <int, String>{};
  final _learnedAliases = <int, Set<String>>{};
  final _indexById = <int, _IndexedBook>{};
  final _cseCache =
      <(String, int), _Cached<({NovelPage page, bool challenge})>>{};
  String? _lastSearchChallengeQuery;
  List<PublicationLibrary>? _publications;
  DateTime? _publicationsAt;
  Future<List<_IndexedBook>>? _index;

  Future<void> prepareSearchIndex() async {
    await _loadIndex();
  }

  bool hasSearchChallengeFor(String query) =>
      _lastSearchChallengeQuery != null &&
      _lastSearchChallengeQuery == query.trim() &&
      query.trim().isNotEmpty;

  List<String> aliasesFor(int id) {
    final result = <String>{
      ...?_indexById[id]?.aliases,
      if (_details[id]?.value.title case final title? when title.isNotEmpty)
        title,
      ...?_learnedAliases[id],
    };
    return result.toList(growable: false);
  }

  void _recordAlias(int id, String title) {
    final trimmed = title.trim();
    if (trimmed.isEmpty) return;
    _learnedAliases.putIfAbsent(id, () => <String>{}).add(trimmed);
  }

  static const _catalogAsset = 'assets/linovelib_catalog.json';

  static const _detailTtl = Duration(minutes: 20);
  static const _missingDetailTtl = Duration(minutes: 5);
  static const _catalogueTtl = Duration(minutes: 20);
  static const _contentTtl = Duration(minutes: 20);
  static const _publicationTtl = Duration(hours: 6);
  static const _searchTtl = Duration(minutes: 2);
  static const _maxContentEntries = 24;

  @override
  Future<List<Novel>> list() async => (await browse()).items;

  @override
  Future<NovelPage> browse({
    NovelSort sort = NovelSort.lastUpdate,
    int page = 1,
    bool refresh = false,
  }) async {
    if (page < 1) throw ArgumentError.value(page, 'page');
    final document = await _client.document(
      _browsePath(sort, page),
      refresh: refresh,
    );
    final parsed = parseNovelList(document);
    _rememberAll(parsed.items);
    final totalPages =
        parsed.totalPages ?? (parsed.items.isEmpty ? page : page + 1);
    return NovelPage(items: parsed.items, page: page, totalPages: totalPages);
  }

  @override
  Future<Novel?> find(int id) async {
    if (LinovelibIds.websiteBook(id) == null) return null;
    final cached = _details[id];
    if (cached != null && cached.fresh(_detailTtl)) return cached.value;
    final known = _known[id];
    if (known != null) return known;
    final index = await _loadIndex();
    for (final entry in index) {
      if (entry.book.id == id) {
        _known[id] = entry.book;
        return entry.book;
      }
    }
    try {
      return await _loadDetail(id);
    } on LinovelibException catch (error) {
      if (error.statusCode == 404) return null;
      rethrow;
    }
  }

  @override
  Future<List<Novel>> search(String query) async =>
      (await searchPage(query)).items;

  @override
  Future<NovelPage> searchPage(
    String query, {
    int page = 1,
    bool refresh = false,
  }) async {
    final term = query.trim();
    if (term.isEmpty) {
      return NovelPage(items: const [], page: page, totalPages: 0);
    }
    final direct = _websiteIdFromQuery(term);
    if (direct != null) return _searchById(direct, page);
    return _searchWithCatalogAndCse(
      term,
      field: BookSearchField.all,
      page: page,
      refresh: refresh,
    );
  }

  @override
  Future<NovelPage> authorPage(
    String author, {
    int page = 1,
    bool refresh = false,
  }) async {
    final index = await _loadIndex();
    if (index.isNotEmpty) {
      final name = await ChineseText.traditionalSearchQuery(author);
      final matches = index
          .where((entry) => sameNovelAuthor(entry.book.author, name))
          .map((entry) => entry.book)
          .toList(growable: false);
      return NovelPage.fromItems(matches, page);
    }
    return super.authorPage(author, page: page, refresh: refresh);
  }

  @override
  Future<NovelPage> searchFilteredPage(
    String query, {
    BookSearchField field = BookSearchField.all,
    int page = 1,
    bool refresh = false,
  }) async {
    final term = query.trim();
    if (term.isEmpty) {
      return NovelPage(items: const [], page: page, totalPages: 0);
    }
    if (field == BookSearchField.id) {
      final id = _websiteIdFromQuery(term);
      if (id != null) return _searchById(id, page);
      return NovelPage(items: const [], page: page, totalPages: 0);
    }
    if (field == BookSearchField.tags) {
      return tagPage(term, page: page, refresh: refresh);
    }
    if (field == BookSearchField.all && _websiteIdFromQuery(term) != null) {
      return _searchById(_websiteIdFromQuery(term)!, page);
    }
    return _searchWithCatalogAndCse(
      term,
      field: field,
      page: page,
      refresh: refresh,
    );
  }

  Future<NovelPage> _searchWithCatalogAndCse(
    String term, {
    required BookSearchField field,
    required int page,
    required bool refresh,
  }) async {
    await ChineseText.prepare();
    final index = await _loadIndex();
    final query = await ChineseText.traditionalSearchQuery(term);
    final entries = index.isNotEmpty
        ? index
        : _known.values
              .map((book) => _IndexedBook(book, const []))
              .toList(growable: false);
    final localMatches = _matchBooks(entries, query, field: field);
    final localPage = NovelPage.fromItems(localMatches, page);

    if (field == BookSearchField.author && localMatches.isNotEmpty) {
      return localPage;
    }

    if (LinovelibCse.supported) {
      try {
        final cse = await _cseSearch(term, page: page, refresh: refresh);
        if (cse.challenge) {
          _lastSearchChallengeQuery = term;
          return localPage;
        }
        if (_lastSearchChallengeQuery == term) {
          _lastSearchChallengeQuery = null;
        }
        var cseItems = cse.page.items;
        if (field == BookSearchField.author) {
          final authorPattern = BookSearch(query, field: BookSearchField.author);
          cseItems = cseItems
              .where(
                (book) =>
                    sameNovelAuthor(book.author, query) ||
                    authorPattern.matches(
                      title: book.title,
                      author: book.author,
                      tags: book.genre,
                      summary: book.summary,
                      id: '${book.id}',
                      scriptFold: ChineseText.traditionalVariant,
                    ),
              )
              .toList(growable: false);
        }
        if (cseItems.isNotEmpty) {
          final ordered = <int, Novel>{};
          final titleMatcher = BookSearch(query, field: BookSearchField.title);
          bool matchesTitle(Novel book) => titleMatcher.matches(
            title: book.title,
            author: book.author,
            tags: book.genre,
            id: '${book.id}',
            extraTitles: aliasesFor(book.id),
            scriptFold: ChineseText.traditionalVariant,
          );
          if (field == BookSearchField.title) {
            for (final item in cseItems) {
              if (matchesTitle(item)) ordered[item.id] = item;
            }
            for (final item in localPage.items) {
              ordered.putIfAbsent(item.id, () => item);
            }
            for (final item in cseItems) {
              ordered.putIfAbsent(item.id, () => item);
            }
          } else {
            for (final item in cseItems) {
              ordered[item.id] = item;
            }
            for (final item in localPage.items) {
              ordered.putIfAbsent(item.id, () => item);
            }
          }
          final cseTotal = cse.page.totalPages ?? page;
          final localTotal = localPage.totalPages ?? page;
          return NovelPage(
            items: List.unmodifiable(ordered.values),
            page: page,
            totalPages: math.max(cseTotal, localTotal),
          );
        }
      } catch (_) {}
    }

    if (localMatches.isNotEmpty) return localPage;
    return NovelPage(items: const [], page: page, totalPages: 0);
  }

  @override
  Future<Novel> detail(Novel novel) async {
    if (LinovelibIds.websiteBook(novel.id) == null) {
      throw const FormatException('这本书来自其他书源，请重新搜索添加');
    }
    return _loadDetail(novel.id);
  }

  @override
  Future<List<NovelChapter>> chapters(int id) async {
    final websiteId = LinovelibIds.websiteBook(id);
    if (websiteId == null) {
      throw const FormatException('这本书来自其他书源，请重新搜索添加');
    }
    final cached = _catalogues[id];
    if (cached != null && cached.fresh(_catalogueTtl)) return cached.value;
    final document = await _client.document('/novel/$websiteId/catalog');
    final chapters = parseCatalogue(document, websiteId);
    if (chapters.isEmpty) throw const FormatException('本书暂无可阅读的章节');
    _catalogues[id] = _Cached(chapters, DateTime.now());
    final detail = _details[id];
    if (detail != null) {
      _details[id] = _Cached(detail.value.withChapters(chapters), detail.at);
    }
    return chapters;
  }

  @override
  Future<String> chapterContent(int novelId, NovelChapter chapter) async {
    final bookId = LinovelibIds.websiteBook(novelId);
    final chapterId = LinovelibIds.websiteChapter(chapter.id);
    if (bookId == null || chapterId == null) {
      throw const FormatException('这一章来自其他书源，请重新打开本书');
    }
    final key = (novelId, chapter.id);
    final cached = _contents[key];
    if (cached != null && cached.fresh(_contentTtl)) return cached.value;
    final text = await _loadChapter(bookId, chapterId);
    _contents[key] = _Cached(text, DateTime.now());
    while (_contents.length > _maxContentEntries) {
      _contents.remove(_contents.keys.first);
    }
    return text;
  }

  @override
  Future<NovelPage> tagPage(
    String tag, {
    int page = 1,
    bool refresh = false,
    bool Function()? current,
    TagProgressCallback? onProgress,
  }) async {
    final terms = tagSearchTerms(tag);
    if (terms.isEmpty) {
      return NovelPage(items: const [], page: page, totalPages: 0);
    }
    final traditionalTerms = await Future.wait(
      terms.map(ChineseText.traditionalSearchQuery),
    );
    final index = await _loadIndex();
    if (index.isNotEmpty) {
      final matches = index
          .where(
            (entry) => traditionalTerms.every(
              (term) =>
                  entry.book.tags.any((tag) => tagKey(tag) == tagKey(term)),
            ),
          )
          .map((entry) => entry.book)
          .toList(growable: false);
      if (matches.isNotEmpty) {
        final result = NovelPage.fromItems(matches, page);
        onProgress?.call(
          TagSearchProgress(
            items: result.items,
            scannedPages: page,
            totalPages: result.totalPages,
          ),
        );
        if (current != null && !current()) {
          return NovelPage(
            items: const [],
            page: page,
            totalPages: result.totalPages,
          );
        }
        return result;
      }
    }
    await _ensureTags();
    final first = _tags[tagKey(traditionalTerms.first)];
    if (first == null) {
      onProgress?.call(
        TagSearchProgress(items: const [], scannedPages: page, totalPages: 0),
      );
      return NovelPage(items: const [], page: page, totalPages: 0);
    }
    final document = await _client.document(
      '/wenku/lastupdate_${first}_0_0_0_0_0_0_${page}_0.html',
      refresh: refresh,
    );
    final parsed = parseNovelList(document);
    var items = parsed.items;
    if (traditionalTerms.length > 1) {
      items = items
          .where(
            (book) => traditionalTerms.every(
              (term) => book.tags.any((tag) => tagKey(tag) == tagKey(term)),
            ),
          )
          .toList(growable: false);
    }
    final totalPages =
        parsed.totalPages ?? (parsed.items.isEmpty ? page : page + 1);
    onProgress?.call(
      TagSearchProgress(
        items: items,
        scannedPages: page,
        totalPages: totalPages,
      ),
    );
    if (current != null && !current()) {
      return NovelPage(items: const [], page: page, totalPages: totalPages);
    }
    return NovelPage(items: items, page: page, totalPages: totalPages);
  }

  @override
  Future<List<PublicationLibrary>> publicationLibraries({
    bool refresh = false,
  }) async {
    final at = _publicationsAt;
    if (!refresh &&
        _publications != null &&
        at != null &&
        DateTime.now().difference(at) < _publicationTtl) {
      return _publications!;
    }
    final document = await _client.document('/sort/', refresh: refresh);
    final parsed = parsePublicationLibraries(document);
    if (parsed.isEmpty) throw const FormatException('暂时没有可用的出版分类');
    _publicationSlugs
      ..clear()
      ..addEntries(
        parsed.map((entry) => MapEntry(entry.library.id, entry.slug)),
      );
    _publications = List.unmodifiable(parsed.map((entry) => entry.library));
    _publicationsAt = DateTime.now();
    return _publications!;
  }

  @override
  Future<NovelPage> browsePublication(
    int libraryId, {
    int page = 1,
    bool refresh = false,
  }) async {
    if (page < 1) throw ArgumentError.value(page, 'page');
    await publicationLibraries();
    final slug = _publicationSlugs[libraryId];
    if (slug == null) {
      throw const FormatException('分类不存在，请刷新后重试');
    }
    final document = await _client.document(
      '/wenku/$slug/$page.html',
      refresh: refresh,
    );
    final parsed = parseNovelList(document);
    _rememberAll(parsed.items);
    final totalPages =
        parsed.totalPages ?? (parsed.items.isEmpty ? page : page + 1);
    return NovelPage(items: parsed.items, page: page, totalPages: totalPages);
  }

  Future<Uint8List> fetchCover(int id, String? url) {
    final websiteId = LinovelibIds.websiteBook(id);
    final resolved = url?.trim();
    if (resolved != null && resolved.isNotEmpty) {
      return _client.image(resolved);
    }
    if (websiteId == null) {
      return Future.error(const FormatException('封面地址缺失'));
    }
    return _client.image(
      '$LinovelibClient.origin/files/article/image/'
      '${websiteId ~/ 1000}/$websiteId/${websiteId}s.jpg',
    );
  }

  Future<Uint8List> fetchImage(String url) => _client.image(url);

  void dispose() => _client.close();

  Future<Novel> _loadDetail(int id) async {
    final cached = _details[id];
    if (cached != null && cached.fresh(_detailTtl)) return cached.value;
    final missingAt = _missingDetails[id];
    if (missingAt != null &&
        DateTime.now().difference(missingAt) < _missingDetailTtl) {
      throw const LinovelibException('书籍不存在或已下架', statusCode: 404);
    }
    final websiteId = LinovelibIds.websiteBook(id);
    if (websiteId == null) {
      throw const FormatException('这本书来自其他书源，请重新搜索添加');
    }
    final document = await _client.document('/novel/$websiteId.html');
    final hasBook =
        document.querySelector('#bookDetailWrapper') != null ||
        (document
                .querySelector('meta[property="og:novel:book_name"]')
                ?.attributes['content']
                ?.trim()
                .isNotEmpty ??
            false);
    if (!hasBook) {
      _missingDetails[id] = DateTime.now();
      throw const LinovelibException('书籍不存在或已下架', statusCode: 404);
    }
    _missingDetails.remove(id);
    var novel = parseNovelDetail(document, websiteId);
    final catalogue = _catalogues[id];
    if (catalogue != null && catalogue.fresh(_catalogueTtl)) {
      novel = novel.withChapters(catalogue.value);
    }
    _details[id] = _Cached(novel, DateTime.now());
    _known[id] = novel;
    _recordAlias(novel.id, novel.title);
    return novel;
  }

  Future<LinovelibChapterOrderRules?> _resolveChapterOrderRules(
    Uri pageUri,
    Document document,
  ) {
    final href = LinovelibChapterOrderRules.chapterlogScriptHref(document);
    if (href == null) return Future.value(null);
    final scriptUri = pageUri.resolve(href);
    final key = scriptUri.toString();
    return _chapterOrderRules.putIfAbsent(key, () async {
      try {
        final script = await _client.scriptText(scriptUri);
        return LinovelibChapterOrderRules.tryParseScript(script) ??
            LinovelibChapterOrderRules.defaultRules;
      } catch (_) {
        return LinovelibChapterOrderRules.defaultRules;
      }
    });
  }

  Future<String> _loadChapter(int bookId, int chapterId) async {
    final blocks = <String>[];
    final visited = <String>{};
    var uri = _client.resolve('/novel/$bookId/$chapterId.html');
    for (var page = 0; page < 40; page++) {
      if (!visited.add(uri.toString())) break;
      final document = await _client.documentUri(uri);
      final rules = await _resolveChapterOrderRules(uri, document);
      blocks.add(parseChapterContent(document, orderRules: rules));
      final info = parseChapterReadInfo(document);
      final next = info?.nextPath;
      if (next == null) break;
      final nextUri = uri.resolve(next);
      final nextChapter = RegExp(
        r'/novel/\d+/(\d+)(?:_\d+)?\.html$',
      ).firstMatch(nextUri.path)?.group(1);
      if (nextChapter == null || int.tryParse(nextChapter) != chapterId) break;
      uri = nextUri;
    }
    if (blocks.isEmpty) throw const FormatException('章节正文为空');
    return blocks.join('\n\n');
  }

  Future<NovelPage> _searchById(int websiteId, int page) async {
    if (page > 1) {
      return NovelPage(items: const [], page: page, totalPages: page - 1);
    }
    try {
      final book = await _loadDetail(LinovelibIds.book(websiteId));
      return NovelPage(items: [book], page: page, totalPages: 1);
    } on LinovelibException catch (error) {
      if (error.statusCode == 404) {
        return NovelPage(items: const [], page: page, totalPages: 0);
      }
      rethrow;
    }
  }

  Future<({NovelPage page, bool challenge})> _cseSearch(
    String query, {
    required int page,
    required bool refresh,
  }) async {
    final key = (query, page);
    if (!refresh) {
      final cached = _cseCache[key];
      if (cached != null && cached.fresh(_searchTtl)) {
        return cached.value;
      }
    }
    final response = await LinovelibCse.fetch(query, page: page);
    if (response.isChallenge) {
      final challengeResult = (
        page: NovelPage(items: const [], page: page, totalPages: page),
        challenge: true,
      );
      _cseCache[key] = _Cached(challengeResult, DateTime.now());
      return challengeResult;
    }
    if (!response.isOk) {
      throw FormatException('CSE search status: ${response.status}');
    }
    final parsed = parseSearchEntriesWithRank([
      for (final entry in response.items)
        (url: entry.url, title: entry.title, snippet: entry.snippet),
    ]);
    final enriched = <Novel>[];
    for (final hit in parsed) {
      final merged = _mergeSearchHitWithCatalog(hit.novel, hit.rank);
      _known[merged.id] = _known[merged.id] ?? merged;
      enriched.add(merged);
    }
    final totalPages = response.hasMore
        ? math.max(response.totalPages, page + 1)
        : (enriched.isEmpty ? 0 : page);
    final result = (
      page: NovelPage(
        items: List.unmodifiable(enriched),
        page: page,
        totalPages: totalPages,
      ),
      challenge: false,
    );
    _cseCache[key] = _Cached(result, DateTime.now());
    return result;
  }

  Novel _mergeSearchHitWithCatalog(Novel hit, int rank) {
    final base = _details[hit.id]?.value ?? _indexById[hit.id]?.book;
    if (base == null) return hit;
    final indexed = _indexById[hit.id];
    var bestTitle = base.title;
    if (rank == 2 && hit.title.isNotEmpty && hit.title != base.title) {
      bestTitle = hit.title;
      _recordAlias(hit.id, hit.title);
    } else if (base.title.endsWith('...') && indexed != null) {
      for (final alias in indexed.aliases) {
        if (!alias.endsWith('...') && alias.length > bestTitle.length) {
          bestTitle = alias;
        }
      }
    }
    final author = base.author.isNotEmpty ? base.author : hit.author;
    final summary = base.summary.isNotEmpty ? base.summary : hit.summary;
    final cover = (base.coverUrl != null && base.coverUrl!.isNotEmpty)
        ? base.coverUrl
        : hit.coverUrl;
    return Novel(
      id: base.id,
      title: bestTitle,
      author: author,
      genre: base.genre,
      summary: summary,
      colors: base.colors,
      chapters: base.chapters,
      isComplete: base.isComplete,
      coverUrl: cover,
      lastUpdate: base.lastUpdate,
      chapterCount: base.chapterCount,
      navigation: base.navigation,
    );
  }

  Future<List<_IndexedBook>> _loadIndex() => _index ??= _readIndex();

  Future<List<_IndexedBook>> _readIndex() async {
    try {
      final raw = await rootBundle.loadString(_catalogAsset);
      final value = jsonDecode(raw);
      if (value is! Map || value['books'] is! List) {
        return const <_IndexedBook>[];
      }
      final books = <_IndexedBook>[];
      for (final entry in (value['books'] as List)) {
        if (entry is! Map) continue;
        final id = entry['id'];
        final title = entry['title'];
        if (id is! int ||
            id <= 0 ||
            id > LinovelibIds.maxWebsiteId ||
            title is! String ||
            title.isEmpty) {
          continue;
        }
        final tags = entry['tags'];
        final genre = tags is List ? tags.whereType<String>().join(' ') : '';
        final rawAliases = entry['aliases'];
        final aliases = rawAliases is List
            ? rawAliases.whereType<String>().toList(growable: false)
            : const <String>[];
        books.add(
          _IndexedBook(
            Novel(
              id: LinovelibIds.book(id),
              title: title,
              author: entry['author'] is String
                  ? entry['author'] as String
                  : '',
              genre: genre,
              summary: entry['summary'] is String
                  ? entry['summary'] as String
                  : '',
              colors: linovelibColorsFor(id),
              isComplete: entry['complete'] == true,
              coverUrl:
                  entry['cover'] is String &&
                      (entry['cover'] as String).isNotEmpty
                  ? entry['cover'] as String
                  : null,
            ),
            aliases,
          ),
        );
      }
      _indexById
        ..clear()
        ..addEntries(books.map((entry) => MapEntry(entry.book.id, entry)));
      return List.unmodifiable(books);
    } catch (_) {
      // A preview build or an older asset set may omit the generated index;
      // fall back to the web search adapter.
      return const <_IndexedBook>[];
    }
  }

  List<Novel> _matchBooks(
    Iterable<_IndexedBook> entries,
    String query, {
    BookSearchField field = BookSearchField.all,
  }) {
    final pattern = BookSearch(query, field: field);
    return entries
        .where(
          (entry) => pattern.matches(
            title: entry.book.title,
            author: entry.book.author,
            tags: entry.book.genre,
            summary: entry.book.summary,
            id: '${entry.book.id}',
            extraTitles: [
              ...entry.aliases,
              ...?_learnedAliases[entry.book.id],
            ],
            extraIds: searchableBookIds(entry.book.id),
            scriptFold: ChineseText.traditionalVariant,
          ),
        )
        .map((entry) => entry.book)
        .toList(growable: false);
  }

  Future<void> _ensureTags() async {
    if (_tags.isNotEmpty) return;
    final document = await _client.document(
      '/wenku/lastupdate_0_0_0_0_0_0_0_1_0.html',
    );
    _tags.addAll(parseTagIds(document));
  }

  void _rememberAll(Iterable<Novel> books) {
    for (final book in books) {
      _known[book.id] = book;
    }
  }

  int? _websiteIdFromQuery(String value) {
    final raw = value.trim();
    // Accept the displayed LN-xxxxx code, but never silently reinterpret a
    // legacy Wenku8 WK- code as a Linovelib site id.
    if (raw.toUpperCase().startsWith('WK-')) return null;
    final normalized = raw.replaceFirst(
      RegExp(r'^LN[\s-]*', caseSensitive: false),
      '',
    );
    final parsed = int.tryParse(normalized);
    if (parsed == null || parsed <= 0) return null;
    final encoded = LinovelibIds.websiteBook(parsed);
    if (encoded != null) return encoded;
    return parsed <= LinovelibIds.maxWebsiteId ? parsed : null;
  }

  static String _browsePath(NovelSort sort, int page) => switch (sort) {
    NovelSort.lastUpdate => '/wenku/lastupdate_0_0_0_0_0_0_0_${page}_0.html',
    NovelSort.postDate => '/wenku/postdate_0_0_0_0_0_0_0_${page}_0.html',
    NovelSort.fullFlag => '/topfull/postdate/$page.html',
    _ => '/top/${sort.apiKey}/$page.html',
  };
}
