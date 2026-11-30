import 'linovelib_ids.dart';

/// Searchable ID variants (`book.id`, website ID, `LN-xxxxx`) for one novel.
List<String> searchableBookIds(int bookId) {
  final websiteId = LinovelibIds.websiteBook(bookId);
  if (websiteId == null) return const [];
  return [
    '$websiteId',
    'LN-$websiteId',
    'LN-${websiteId.toString().padLeft(5, '0')}',
  ];
}

/// A metadata query for the device's known books. Keywords are partial matches;
/// spaces join terms with AND, while # limits a term to tags/classification.
enum BookSearchField {
  all('全部', '书名、作者、标签、书籍 ID'),
  title('书名', '只搜索书名'),
  author('作者', '只搜索作者'),
  tags('标签', '如：奇幻、女性视角'),
  id('书籍 ID', '输入完整书籍 ID');

  const BookSearchField(this.label, this.hint);
  final String label, hint;
}

class BookSearch {
  BookSearch(String query, {this.field = BookSearchField.all})
    : terms = [
        for (final part in _width(query).trim().split(RegExp(r'\s+')))
          if (part.isNotEmpty)
            (
              tag: part.startsWith('#'),
              text: _normalize(part.startsWith('#') ? part.substring(1) : part),
            ),
      ];
  final List<({bool tag, String text})> terms;
  final BookSearchField field;

  static String _width(String value) => String.fromCharCodes([
    for (final rune in value.runes)
      if (rune >= 0xff01 && rune <= 0xff5e)
        rune - 0xfee0
      else if (rune == 0x3000)
        0x20
      else
        rune,
  ]);
  static final _spacing = RegExp(r'[\s·・_\-—–，,。.:：()（）\[\]【】「」『』《》]');
  static String _normalize(String value) =>
      _width(value).toLowerCase().replaceAll(_spacing, '');

  bool matches({
    required String title,
    required String author,
    required String tags,
    String summary = '',
    String id = '',
    String classification = '',
    Iterable<String> extraTitles = const [],
    Iterable<String> extraIds = const [],
    String Function(String)? scriptFold,
  }) {
    if (terms.isEmpty) return true;
    String normalizeValue(String value) {
      final folded = scriptFold != null ? scriptFold(value) : value;
      return _normalize(folded);
    }

    final titleParts = [
      title,
      for (final alias in extraTitles)
        if (alias.isNotEmpty && alias != title) alias,
    ];
    final tagText = normalizeValue('$tags $classification');
    final idCandidates = <String>{
      if (id.isNotEmpty) id.toLowerCase(),
      if (id.isNotEmpty) _normalize(id),
      for (final extra in extraIds) ...[
        if (extra.isNotEmpty) extra.toLowerCase(),
        if (extra.isNotEmpty) _normalize(extra),
      ],
    };
    final fields = switch (field) {
      BookSearchField.title => [normalizeValue(titleParts.join(' '))],
      BookSearchField.author => [normalizeValue(author)],
      BookSearchField.tags => [tagText],
      BookSearchField.id => const <String>[],
      BookSearchField.all => [
        normalizeValue(titleParts.join(' ')),
        normalizeValue(author),
        tagText,
        normalizeValue(summary),
      ],
    };
    return terms.every((term) {
      final needle = scriptFold != null
          ? _normalize(scriptFold(term.text))
          : term.text;
      if (needle.isEmpty) return false;
      if (field == BookSearchField.id) {
        return idCandidates.contains(needle);
      }
      if (term.tag) return tagText.contains(needle);
      return idCandidates.contains(needle) ||
          fields.any((candidate) => candidate.contains(needle));
    });
  }
}
