/// Turns the queue's item names into what the player shows for an episode.
///
/// A queue item is named "S1E2 · Title" (or "S1 E2 · Title" for a download),
/// but Title is whatever the source supplied, and IPTV providers mostly repeat
/// the show and number in it: "Dark - S01E02 - Lies". These pull out the part
/// worth reading, and say so when there isn't one.
library;

import 'title_keys.dart';

final _code = RegExp(r'\bS\d{1,3}\s*[.\-]?\s*E\d{1,4}\b|\b\d{1,2}x\d{2,3}\b',
    caseSensitive: false);
final _edges = RegExp(r'^[\s\-–—·:|._]+|[\s\-–—·:|._]+$');
final _generic =
    RegExp(r'^(episode|ep|e)[\s.#]*\d{1,4}$', caseSensitive: false);

/// The episode's own name, or null when [raw] only restates the show or the
/// episode number. A bare number is only a restatement when it is [episode]'s
/// own: real episodes are called "33" and "1984".
String? episodeName(String raw, {required int episode, String? showTitle}) {
  var s = raw;
  final codes = _code.allMatches(raw).toList();
  if (codes.isNotEmpty) s = raw.substring(codes.last.end);
  s = s.replaceAll(_edges, '');
  if (s.isEmpty || _generic.hasMatch(s)) return null;
  if (int.tryParse(s) == episode) return null;
  // titleKey is empty for non-Latin text, where equal keys mean nothing.
  final key = titleKey(s);
  if (showTitle != null && key.isNotEmpty && key == titleKey(showTitle)) {
    return null;
  }
  return s;
}

/// "S1 E2 · Lies", or just "S1 E2" when no name is known.
String episodeLabel(int season, int episode, String? name) =>
    name == null ? 'S$season E$episode' : 'S$season E$episode · $name';
