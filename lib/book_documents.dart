import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'book_import_limits.dart';
import 'local_platform.dart';
import 'portable_book_prepare.dart';

class BookDocumentSelection {
  const BookDocumentSelection({
    required this.name,
    this.path,
    this.error,
    this.originReference,
    this.originName,
  }) : token = null,
       reference = null,
       assert((path == null) != (error == null));
  const BookDocumentSelection.pending({required this.name, required this.token})
    : path = null,
      reference = null,
      originReference = null,
      originName = null,
      error = null;
  const BookDocumentSelection.linked({
    required this.name,
    required this.reference,
  }) : path = null,
       token = null,
       originReference = null,
       originName = null,
       error = null;
  final String name;
  final String? path, error, token, reference;
  final String? originReference, originName;

  factory BookDocumentSelection.fromMap(Map<dynamic, dynamic> value) =>
      value['reference'] is String
      ? BookDocumentSelection.linked(
          name: value['name'] as String,
          reference: value['reference'] as String,
        )
      : value['token'] is String
      ? BookDocumentSelection.pending(
          name: value['name'] as String,
          token: value['token'] as String,
        )
      : BookDocumentSelection(
          name: value['name'] as String,
          path: value['path'] as String?,
          error: value['error'] as String?,
        );
}

class BookScanFolder {
  const BookScanFolder({
    required this.name,
    required this.automatic,
    required this.readable,
    this.allStorage = false,
  });
  factory BookScanFolder.fromMap(Map<dynamic, dynamic> value) => BookScanFolder(
    name: value['name'] as String,
    automatic: value['automatic'] == true,
    readable: value['readable'] == true,
    allStorage: value['all'] == true,
  );
  final String name;
  final bool automatic, readable;
  final bool allStorage;
}

class BookOpenRequest {
  const BookOpenRequest({
    required this.id,
    required this.name,
    required this.canLink,
    this.sourceName,
    this.sourceLocation,
    this.canLocate = false,
    this.canMove = false,
    this.error,
  });
  factory BookOpenRequest.fromMap(Map<dynamic, dynamic> value) =>
      BookOpenRequest(
        id: value['id'] as String,
        name: value['name'] as String,
        canLink: value['canLink'] == true,
        sourceName: value['sourceName'] as String?,
        sourceLocation: value['sourceLocation'] as String?,
        canLocate: value['canLocate'] == true,
        canMove: value['canMove'] == true,
        error: value['error'] as String?,
      );
  final String id, name;

  /// Whether the supplied source can be retained without another file picker.
  /// A temporary read grant alone must not be stored as a library reference.
  final bool canLink;

  /// Human-readable provider metadata, never an opaque URI or guessed path.
  final String? sourceName, sourceLocation;

  /// The system picker accepts an initial document hint, not a guaranteed jump.
  final bool canLocate;

  /// The host can delete this TXT/EPUB after its independent copy is verified.
  final bool canMove;
  final String? error;
}

typedef BookScanEntry = ({String token, String name});

class BookScanSnapshot {
  const BookScanSnapshot({
    required this.books,
    this.total = 0,
    this.unchanged = 0,
    this.warnings = const [],
    this.details = const {},
  });
  final List<BookScanEntry> books;
  final int total, unchanged;
  final List<String> warnings;
  final Map<String, ({int? size, String folder})> details;
}

class BookDocuments {
  BookDocuments({PortableBookPreparer? preparer}) : _preparer = preparer;
  final PortableBookPreparer? _preparer;
  static Future<PortableBookPreparer>? _portable;
  static const channel = MethodChannel('org.mewx.wenku8/book_documents');

  Future<PortableBookPreparer> _portablePreparer() async {
    if (_preparer case final value?) return value;
    final loading = _portable ??= () async {
      final cache = await getTemporaryDirectory();
      final directory = Directory('${cache.path}/portable-book-import');
      await PortableBookPreparer.clearPreviousRuns(directory);
      final token = ServicesBinding.rootIsolateToken;
      if (token == null) throw StateError('文件转换服务尚未初始化，请重试');
      return PortableBookPreparer(
        directory: directory,
        textCodecToken: token,
        decodeNames: (names) async => (await channel.invokeListMethod<String>(
          'decodeBookNames',
          {'names': names},
        ))!,
        convert: _prepareNative,
        extractKindle: (source, output) async =>
            (await channel.invokeMethod<int>('extractKindle', {
              'path': source,
              'output': output,
            }))!,
        extractPdf: Platform.isIOS || LocalPlatform.harmony
            ? (name, source, output) => channel.invokeMethod<void>(
                'extractPdf',
                {'name': name, 'path': source, 'output': output},
              )
            : null,
      );
    }();
    try {
      return await loading;
    } catch (_) {
      if (identical(_portable, loading)) _portable = null;
      rethrow;
    }
  }

  static Future<List<PreparedBookDocument>> _prepareNative(
    String name,
    String path,
  ) async {
    final values = await channel.invokeListMethod<dynamic>('prepareBook', {
      'name': name,
      'path': path,
    });
    return [
      for (final value in values ?? const [])
        (
          name: value['name'] as String,
          path: value['path'] as String?,
          error: value['error'] as String?,
        ),
    ];
  }

  Future<BookOpenRequest?> pendingOpen() async {
    try {
      final value = await channel.invokeMapMethod<String, dynamic>(
        'pendingBookOpen',
      );
      return value == null ? null : BookOpenRequest.fromMap(value);
    } on MissingPluginException {
      return null;
    }
  }

  Future<BookDocumentSelection> resolveOpen(
    String id, {
    bool copy = false,
  }) async => BookDocumentSelection.fromMap(
    (await channel.invokeMapMethod<String, dynamic>('resolveBookOpen', {
      'id': id,
      'copy': copy,
    }))!,
  );

  Future<BookDocumentSelection?> authorizeOpen(String id) async {
    final value = await channel.invokeMapMethod<String, dynamic>(
      'pickBookOpenReference',
      {'id': id},
    );
    return value == null ? null : BookDocumentSelection.fromMap(value);
  }

  Future<void> finishOpen(String id) =>
      channel.invokeMethod<void>('finishBookOpen', {'id': id});

  /// Deletes only the offered original after native streaming comparison with
  /// the committed app-owned copy. Hosts distinguish a refused deletion from
  /// an uncertain provider result; callers must not retry the latter blindly.
  Future<void> deleteOpenSource(String id, String copyPath) => channel
      .invokeMethod<void>('deleteBookOpenSource', {'id': id, 'path': copyPath});

  Future<BookDocumentSelection?> pickImage() async {
    final value = await channel.invokeMapMethod<String, dynamic>('pickImage');
    return value == null
        ? null
        : BookDocumentSelection(
            name: value['name'] as String,
            path: value['path'] as String,
          );
  }

  Future<BookDocumentSelection?> pickFont() async {
    final value = await channel.invokeMapMethod<String, dynamic>('pickFont');
    return value == null
        ? null
        : BookDocumentSelection(
            name: value['name'] as String,
            path: value['path'] as String,
          );
  }

  /// Copies the chosen dictionary files into controlled temporary storage.
  /// The dictionary repository must commit its own copies, then release these
  /// selections; no external URI grant is retained as a dictionary location.
  /// Hosts accept at most 64 files and stream no more than 512 MiB per file.
  Future<List<BookDocumentSelection>> pickDictionaryFiles() async {
    final values = await channel.invokeListMethod<dynamic>(
      'pickDictionaryFiles',
    );
    return [
      for (final value in values ?? const [])
        BookDocumentSelection.fromMap(value as Map<dynamic, dynamic>),
    ];
  }

  static const Set<String> _defaultDesktopFormats = {
    'epub',
    'txt',
    'kindle',
    'pdf',
    'fb2',
    'docx',
    'rtf',
    'html',
    'markdown',
    'zip',
  };

  Future<File> _desktopScanFile() async {
    final support = await getApplicationSupportDirectory();
    await support.create(recursive: true);
    return File('${support.path}/desktop-scan.json');
  }

  Future<Map<String, dynamic>> _readDesktopScanState() async {
    final file = await _desktopScanFile();
    if (!await file.exists()) return {};
    try {
      final raw = await file.readAsString();
      if (raw.isEmpty) return {};
      final decoded = jsonDecode(raw);
      return decoded is Map ? Map<String, dynamic>.from(decoded) : {};
    } catch (_) {
      return {};
    }
  }

  Future<void> _writeDesktopScanState(Map<String, dynamic> state) async {
    final file = await _desktopScanFile();
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(state), flush: true);
    await tmp.rename(file.path);
  }

  static Set<String> _desktopFormatsFromState(Map<String, dynamic> state) {
    final raw = state['formats'];
    if (raw is! List) return Set<String>.from(_defaultDesktopFormats);
    return raw
        .whereType<String>()
        .where(_defaultDesktopFormats.contains)
        .toSet();
  }

  Future<BookScanFolder?> scanFolderInfo() async {
    if (LocalPlatform.desktop) {
      final state = await _readDesktopScanState();
      final path = state['path'];
      final name = state['name'];
      if (path is! String || path.isEmpty || name is! String || name.isEmpty) {
        return null;
      }
      final readable = await Directory(path).exists();
      return BookScanFolder(
        name: name,
        automatic: state['automatic'] == true,
        readable: readable,
      );
    }
    try {
      final value = await channel.invokeMapMethod<String, dynamic>(
        'scanFolderInfo',
      );
      return value == null ? null : BookScanFolder.fromMap(value);
    } on MissingPluginException {
      return null;
    }
  }

  Future<BookScanFolder?> selectScanFolder() async {
    if (LocalPlatform.desktop) {
      final picked = await channel.invokeMapMethod<String, dynamic>(
        'pickDirectory',
      );
      if (picked == null) return null;
      final path = picked['path'] as String?;
      final name = picked['name'] as String?;
      if (path == null || path.isEmpty || name == null || name.isEmpty) {
        return null;
      }
      final state = await _readDesktopScanState();
      state['path'] = path;
      state['name'] = name;
      state['imported'] = <String, String>{};
      await _writeDesktopScanState(state);
      return BookScanFolder(
        name: name,
        automatic: state['automatic'] == true,
        readable: true,
      );
    }
    final value = await channel.invokeMapMethod<String, dynamic>(
      'selectScanFolder',
    );
    return value == null ? null : BookScanFolder.fromMap(value);
  }

  Future<void> setScanAutomatic(bool value) async {
    if (LocalPlatform.desktop) {
      final state = await _readDesktopScanState();
      state['automatic'] = value;
      await _writeDesktopScanState(state);
      return;
    }
    await channel.invokeMethod<void>('setScanAutomatic', {'value': value});
  }

  Future<BookScanFolder?> selectAllScan() async {
    final value = await channel.invokeMapMethod<String, dynamic>(
      'selectAllScan',
    );
    return value == null ? null : BookScanFolder.fromMap(value);
  }

  Future<void> disconnectScanFolder() async {
    if (LocalPlatform.desktop) {
      final state = await _readDesktopScanState();
      state.remove('path');
      state.remove('name');
      state.remove('imported');
      state['automatic'] = false;
      await _writeDesktopScanState(state);
      return;
    }
    await channel.invokeMethod<void>('disconnectScanFolder');
  }

  Future<Set<String>> scanFormats() async {
    if (LocalPlatform.desktop) {
      final state = await _readDesktopScanState();
      return _desktopFormatsFromState(state);
    }
    try {
      final extensions = await channel.invokeListMethod<String>('scanFormats');
      return extensions == null
          ? bookFormatLabels.keys.toSet()
          : extensions.map((e) => bookFormatKey('book.$e')).toSet();
    } on MissingPluginException {
      return bookFormatLabels.keys.toSet();
    }
  }

  Future<void> setScanFormats(Set<String> formats) async {
    if (LocalPlatform.desktop) {
      final state = await _readDesktopScanState();
      state['formats'] = formats
          .where(_defaultDesktopFormats.contains)
          .toList(growable: false);
      await _writeDesktopScanState(state);
      return;
    }
    await channel.invokeMethod<void>('setScanFormats', {
      'extensions': bookFormatExtensions(formats).toList(),
    });
  }

  Future<BookScanSnapshot> scanBooks() async {
    if (LocalPlatform.desktop) {
      final state = await _readDesktopScanState();
      final rootPath = state['path'];
      if (rootPath is! String || rootPath.isEmpty) {
        throw const FormatException('请先选择要扫描的文件夹');
      }
      final root = Directory(rootPath);
      if (!await root.exists()) {
        throw const FormatException('文件夹不存在或权限已失效，请重新选择');
      }
      final extensions = bookFormatExtensions(_desktopFormatsFromState(state))
          .map((e) => e.toLowerCase())
          .toSet();
      final importedRaw = state['imported'];
      final imported = importedRaw is Map
          ? Map<String, dynamic>.from(importedRaw)
          : <String, dynamic>{};

      final books = <BookScanEntry>[];
      final details = <String, ({int? size, String folder})>{};
      final warnings = <String>[];
      var total = 0, unchanged = 0;

      await for (final entity in root.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        final full = entity.path;
        final sep = Platform.pathSeparator;
        final name = full.split(sep).last;
        if (name.startsWith('.')) continue;
        final dot = name.lastIndexOf('.');
        if (dot < 0) continue;
        final ext = name.substring(dot + 1).toLowerCase();
        if (!extensions.contains(ext)) continue;

        final stat = await entity.stat();
        if (stat.size <= 0 || stat.size > localBookByteLimit(name)) {
          if (stat.size > localBookByteLimit(name) && warnings.length < 8) {
            warnings.add('$name: ${localBookSizeMessage(name)}');
          }
          continue;
        }
        total++;
        final sig = '${stat.size}:${stat.modified.millisecondsSinceEpoch}';
        if (imported[full] == sig) {
          unchanged++;
          continue;
        }
        var relFolder = '';
        if (full.startsWith(rootPath)) {
          var sub = full.substring(rootPath.length);
          if (sub.startsWith(sep)) sub = sub.substring(1);
          final idx = sub.lastIndexOf(sep);
          if (idx > 0) relFolder = sub.substring(0, idx);
        }
        books.add((token: full, name: name));
        details[full] = (size: stat.size, folder: relFolder);
        if (books.length >= 2000) break;
      }
      books.sort((a, b) => a.name.compareTo(b.name));
      return BookScanSnapshot(
        books: books,
        total: total,
        unchanged: unchanged,
        warnings: warnings,
        details: details,
      );
    }
    final value = (await channel.invokeMapMethod<String, dynamic>(
      'scanBooks',
    ))!;
    return BookScanSnapshot(
      books: [
        for (final book in value['books'] as List)
          (token: book['token'] as String, name: book['name'] as String),
      ],
      total: value['total'] as int,
      unchanged: value['unchanged'] as int,
      warnings: (value['warnings'] as List).cast<String>(),
      details: {
        for (final book in value['books'] as List)
          book['token'] as String: (
            size: book['size'] as int?,
            folder: book['folder'] as String? ?? '',
          ),
      },
    );
  }

  Future<BookDocumentSelection> stageScanBook(String token) async {
    if (LocalPlatform.desktop) {
      final name = token.split(Platform.pathSeparator).last;
      return BookDocumentSelection(name: name, path: token);
    }
    final value = (await channel.invokeMapMethod<String, dynamic>(
      'stageScanBook',
      {'token': token},
    ))!;
    return BookDocumentSelection(
      name: value['name'] as String,
      path: value['path'] as String,
    );
  }

  Future<BookDocumentSelection> linkScanBook(String token) async {
    if (LocalPlatform.desktop) {
      final name = token.split(Platform.pathSeparator).last;
      return BookDocumentSelection.linked(name: name, reference: token);
    }
    return BookDocumentSelection.fromMap(
      (await channel.invokeMapMethod<String, dynamic>('linkScanBook', {
        'token': token,
      }))!,
    );
  }

  Future<void> markScanBook(String token) async {
    if (LocalPlatform.desktop) {
      final file = File(token);
      if (!await file.exists()) return;
      final stat = await file.stat();
      final state = await _readDesktopScanState();
      final importedRaw = state['imported'];
      final imported = importedRaw is Map
          ? Map<String, dynamic>.from(importedRaw)
          : <String, dynamic>{};
      imported[token] = '${stat.size}:${stat.modified.millisecondsSinceEpoch}';
      state['imported'] = imported;
      await _writeDesktopScanState(state);
      return;
    }
    await channel.invokeMethod<void>('markScanBook', {'token': token});
  }

  Future<void> finishBookScan() async {
    if (LocalPlatform.desktop) return;
    await channel.invokeMethod<void>('finishBookScan');
  }

  Future<BookDocumentSelection?> pickTextReference() async {
    final value = await channel.invokeMapMethod<String, dynamic>(
      'pickTextReference',
    );
    return value == null ? null : BookDocumentSelection.fromMap(value);
  }

  Future<BookDocumentSelection?> pickOriginalReference() async {
    final value = await channel.invokeMapMethod<String, dynamic>(
      'pickOriginalReference',
    );
    return value == null ? null : BookDocumentSelection.fromMap(value);
  }

  Future<String> stagedTextReference(String path) async => (await channel
      .invokeMethod<String>('stagedTextReference', {'path': path}))!;
  Future<({String name, String path})?> pickBook() async {
    final value = await channel.invokeMapMethod<String, dynamic>('pickBook');
    return value == null
        ? null
        : (name: value['name'] as String, path: value['path'] as String);
  }

  Future<List<BookDocumentSelection>> pickBooks() async {
    final values = await channel.invokeListMethod<dynamic>('pickBooks');
    return [
      for (final value in values ?? const [])
        BookDocumentSelection(
          name: value['name'] as String,
          path: value['path'] as String?,
          error: value['error'] as String?,
        ),
    ];
  }

  /// Select references, not copies of an entire library. Existing pickBooks
  /// callers retain their ready-to-read path contract.
  Future<List<BookDocumentSelection>> pickForImport() async {
    final values = await channel.invokeListMethod<dynamic>('pickBooks', {
      'deferred': true,
      'linkOriginals': true,
    });
    return [
      for (final value in values ?? const [])
        BookDocumentSelection.fromMap(value),
    ];
  }

  Future<List<BookDocumentSelection>> pickCopiesForImport() async {
    final values = await channel.invokeListMethod<dynamic>('pickBooks', {
      'deferred': true,
    });
    return [
      for (final value in values ?? const [])
        BookDocumentSelection.fromMap(value),
    ];
  }

  Future<BookDocumentSelection> stageForImport(
    BookDocumentSelection book,
  ) async {
    if (book.token == null) return book;
    final value = (await channel.invokeMapMethod<String, dynamic>(
      'stageImportBook',
      {'token': book.token},
    ))!;
    return BookDocumentSelection.fromMap(value);
  }

  Future<void> releaseBooks(Iterable<BookDocumentSelection> books) async {
    final selections = books.toList();
    Object? failure;
    StackTrace? failureStack;
    try {
      final preparer =
          _preparer ?? (_portable == null ? null : await _portable);
      await preparer?.releasePaths(
        selections.map((book) => book.path).whereType<String>(),
      );
    } catch (error, stack) {
      failure = error;
      failureStack = stack;
    }
    try {
      await channel.invokeMethod<void>('releaseBooks', {
        'paths': selections
            .map((book) => book.path)
            .whereType<String>()
            .toSet()
            .toList(),
        if (selections.any((book) => book.token != null))
          'tokens': selections
              .map((book) => book.token)
              .whereType<String>()
              .toSet()
              .toList(),
      });
    } on MissingPluginException {
      // Hosts without deferred staging do not retain copies to release.
    } catch (error, stack) {
      failure ??= error;
      failureStack ??= stack;
    }
    if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
  }

  /// Existing TXT/EPUB callers keep their original, platform-independent path.
  /// MOBI is reconstructed as EPUB and ZIP yields a batch of staged originals.
  Future<List<BookDocumentSelection>> prepareBook(
    BookDocumentSelection book,
  ) async {
    if (book.error != null ||
        book.path == null && book.reference == null ||
        RegExp(r'\.(txt|epub)$', caseSensitive: false).hasMatch(book.name)) {
      return [book];
    }
    try {
      final portableFormat =
          RegExp(
            r'\.(zip|html?|xhtml|md|markdown|fb2|docx|rtf|mobi|azw|azw3|prc|pdf)$',
            caseSensitive: false,
          ).hasMatch(book.name) &&
          (_preparer != null ||
              Platform.isIOS ||
              LocalPlatform.harmony ||
              LocalPlatform.desktop);
      BookDocumentSelection? working;
      try {
        if (portableFormat && book.reference != null) {
          working = BookDocumentSelection.fromMap(
            (await channel.invokeMapMethod<String, dynamic>(
              'stageLinkedDocument',
              {'reference': book.reference},
            ))!,
          );
        }
        final List<PreparedBookDocument> values;
        if (portableFormat) {
          values = await (await _portablePreparer()).prepare(
            book.name,
            working?.path ?? book.path!,
          );
        } else if (book.reference != null) {
          final converted = await channel.invokeListMethod<dynamic>(
            'prepareLinkedDocument',
            {'name': book.name, 'reference': book.reference},
          );
          values = [
            for (final value in converted ?? const [])
              (
                name: value['name'] as String,
                path: value['path'] as String?,
                error: value['error'] as String?,
              ),
          ];
        } else {
          values = await _prepareNative(book.name, book.path!);
        }
        return [
          for (final value in values)
            BookDocumentSelection(
              name: value.name,
              path: value.path,
              error: value.error,
              originReference: book.reference,
              originName: book.reference == null ? null : book.name,
            ),
        ];
      } finally {
        if (working != null) await releaseBooks([working]);
      }
    } on PlatformException catch (failure) {
      return [
        BookDocumentSelection(
          name: book.name,
          error: failure.message ?? '无法解析这本书',
        ),
      ];
    }
  }

  Future<String> decodeText(String path, {String encoding = 'auto'}) async =>
      (await channel.invokeMethod<String>('decodeText', {
        'path': path,
        'encoding': encoding,
      }))!;
  Future<String> decodeTextFile(
    String path, {
    String encoding = 'auto',
  }) async => (await channel.invokeMethod<String>('decodeTextFile', {
    'path': path,
    'encoding': encoding,
  }))!;
  Future<Map<String, dynamic>?> connect({required bool create}) => channel
      .invokeMapMethod<String, dynamic>(create ? 'createSync' : 'openSync');
  Future<Map<String, dynamic>?> info() =>
      channel.invokeMapMethod<String, dynamic>('syncInfo');
  Future<({File before, File output})> read() async {
    final value = await channel.invokeMapMethod<String, dynamic>('readSync');
    if (value == null) throw const FormatException('无法读取云同步文件');
    return (before: File(value['path']), output: File(value['outputPath']));
  }

  Future<void> write(File before, File next) => channel.invokeMethod<void>(
    'writeSync',
    {'path': next.path, 'expectedPath': before.path},
  );
  Future<void> disconnect() => channel.invokeMethod<void>('disconnectSync');
  Future<File?> recovery(String which) async {
    final path = await channel.invokeMethod<String>('recoverSync', {
      'which': which,
    });
    return path == null ? null : File(path);
  }
}
