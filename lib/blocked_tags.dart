import 'app_language.dart';
import 'catalog.dart';

/// An exact-tag rule. Stored labels remain separate from their match keys.
class BlockedTags {
  const BlockedTags._(this.tags, this._keys);

  static const preferenceKey = 'blockedTags';
  static const empty = BlockedTags._(<String>{}, <String>{});

  factory BlockedTags(Iterable<String> values) {
    final tags = <String>{};
    final keys = <String>{};
    for (final value in values) {
      final tag = value.trim();
      if (tag.isEmpty || RegExp(r'[\x00-\x1f]').hasMatch(tag)) {
        throw const FormatException('标签不能为空或包含控制字符');
      }
      final canonical = _canonicalKeys(tag);
      if (canonical.any((key) => !keys.contains(key))) {
        tags.add(tag);
        keys.addAll(canonical);
      }
    }
    return tags.isEmpty
        ? empty
        : BlockedTags._(Set.unmodifiable(tags), Set.unmodifiable(keys));
  }

  static BlockedTags fromRecord(Object? record) {
    if (record is! List || record.any((value) => value is! String)) {
      return empty;
    }
    try {
      return BlockedTags(record.cast<String>());
    } on FormatException {
      return empty;
    }
  }

  /// Normalize saved rule text while indexing both script forms so blocking
  /// matches Simplified local books and Traditional Linovelib catalogue tags.
  static Future<BlockedTags> fromInput(Iterable<String> values) async {
    final normalized = <String>[];
    final extraKeys = <String>{};
    for (final value in values) {
      final trimmed = value.trim();
      if (trimmed.isEmpty) continue;
      final simplified = await ChineseText.searchQuery(trimmed);
      final traditional = await ChineseText.traditionalSearchQuery(trimmed);
      normalized.add(simplified);
      extraKeys
        ..add(_key(trimmed))
        ..add(_key(simplified))
        ..add(_key(traditional));
    }
    final base = BlockedTags(normalized);
    if (base.isEmpty) return base;
    return BlockedTags._(
      base.tags,
      Set.unmodifiable({...base._keys, ...extraKeys}),
    );
  }

  final Set<String> tags;
  final Set<String> _keys;
  bool get isEmpty => tags.isEmpty;
  bool get isNotEmpty => tags.isNotEmpty;
  bool blocks(Novel book) =>
      book.tags.any((tag) => _canonicalKeys(tag).any(_keys.contains));
  bool sameAs(BlockedTags other) =>
      _keys.length == other._keys.length && _keys.every(other._keys.contains);
  List<String> toRecord() => tags.toList(growable: false);

  static String _key(String tag) => tag.trim().toLowerCase();
  static Iterable<String> _canonicalKeys(String tag) {
    final key = _key(tag);
    if (key.isEmpty) return const [];
    final traditional = _key(ChineseText.traditionalVariant(tag));
    return traditional.isNotEmpty && traditional != key
        ? [key, traditional]
        : [key];
  }
}
