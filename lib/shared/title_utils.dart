/// Display-side cleanup of raw IPTV item names. Providers ship titles like
/// "02 - The Godfather - 1972 [MULTI-SUB]" or "EN - Vivarium [MULTI-SUB]";
/// on cards we want the *real* title, with the language surfaced as a small
/// chip instead of baked into the text. Purely cosmetic — matching/lookup
/// logic keeps using the raw names.
class TitleParts {
  final String title;
  final String? lang; // e.g. "EN" — null when no language tag was present
  const TitleParts(this.title, this.lang);
}

final _langPrefix =
    RegExp(r'^\s*([A-Z]{2,3})\s*[|:\-–]\s+', caseSensitive: true);
final _indexPrefix = RegExp(r'^\s*\d{1,4}\s*[-.]\s*');
final _bracketTags = RegExp(r'\s*[\[(][^\])]*[\])]');
final _trailingYear = RegExp(r'\s*[-–]\s*(19|20)\d{2}\s*$');
final _qualityTokens = RegExp(
    r'\b(4k|uhd|fhd|hd|sd|hevc|x26[45]|2160p|1080p|720p|480p|multi(-?sub)?|vip|dubbed|sub(bed)?)\b',
    caseSensitive: false);
final _spaces = RegExp(r'\s{2,}');

TitleParts cleanTitle(String raw) {
  var s = raw.trim();
  String? lang;

  // Order matters: index first ("02 - EN - Title"), then the language tag.
  s = s.replaceFirst(_indexPrefix, '');
  final lm = _langPrefix.firstMatch(s);
  if (lm != null) {
    lang = lm.group(1);
    s = s.substring(lm.end);
  }
  s = s
      .replaceAll(_bracketTags, '')
      .replaceAll(_qualityTokens, '')
      .replaceFirst(_trailingYear, '')
      .replaceAll(_spaces, ' ')
      .trim();
  // Never render an empty title — fall back to the raw name (and if even the
  // trimmed raw is empty, keep the original string rather than nothing).
  if (s.isNotEmpty) return TitleParts(s, lang);
  final fallback = raw.trim();
  return TitleParts(fallback.isNotEmpty ? fallback : raw, lang);
}

final _releaseYear =
    RegExp(r'[(\[]((?:19|20)\d{2})[)\]]|\s[-–]\s*((?:19|20)\d{2})\s*$');

/// The release year a raw name states outright: "Dune (2021)", "Dune - 2021".
/// A bare trailing number is not trusted, because it can be the title itself
/// ("Blade Runner 2049").
int? statedYear(String raw) {
  final m = _releaseYear.firstMatch(raw);
  return m == null ? null : int.parse(m.group(1) ?? m.group(2)!);
}

/// Could these be the same film? Sources disagree by a year over festival and
/// general release dates, and an unknown year rules nothing out.
bool yearsAgree(int? a, int? b) =>
    a == null || b == null || (a - b).abs() <= 1;

/// Title keys are lowercase; a card built from one shouldn't read that way.
String titleCase(String s) => s
    .split(' ')
    .map((w) => w.isEmpty ? w : '${w[0].toUpperCase()}${w.substring(1)}')
    .join(' ');
