import 'dart:convert';

import '../../data/models/models.dart';
import '../../data/repositories/library_repository.dart';

/// What the player was doing, written down so it survives the process dying.
///
/// The case this exists for: you pause an episode on a Google TV, go and do
/// something else, the box drops into its screensaver, and by the time you come
/// back Android has reclaimed the app. Nothing in Flutter survives that — the
/// engine is gone and the next launch starts at the shell — so the app came
/// back to Home and rebuilt the world while the thing you were actually
/// watching was simply forgotten.
///
/// Written at every playback checkpoint and whenever the app goes to the
/// background (the last moment a doomed process reliably gets), and **deleted
/// in the player's dispose** — which is the whole trick. A deliberate exit runs
/// dispose and leaves nothing behind; a kill doesn't, so the record is still
/// there on the next launch and means "this was interrupted".
///
/// Device-local by construction: the key is deliberately NOT in
/// `kSyncedSettings`, because "which screen this box had open" is not a fact
/// about the account, and pushing it would have the TV reopening a player on
/// the phone.
class PlaybackSession {
  const PlaybackSession({
    required this.queue,
    required this.index,
    required this.positionMs,
    required this.durationMs,
    required this.savedAt,
    this.title,
    this.isShow = false,
    this.episodes,
    this.overviews,
    this.iptvUrl,
    this.urls = const {},
  });

  final List<StreamItem> queue;
  final int index;
  final int positionMs;
  final int durationMs;

  /// Millis since epoch of the last write — the freshness check on the way
  /// back in.
  final int savedAt;

  // The [AuroraPlayContext] the player was opened with, flattened. Kept as
  // plain fields rather than the context object so this file stays free of the
  // player's widget layer.
  final String? title;
  final bool isShow;
  final List<(int, int)>? episodes;
  final List<String?>? overviews;
  final String? iptvUrl;

  /// Resolved stream urls by queue index — the debrid links that were already
  /// paid for with a scrape. Restoring with these is what makes coming back
  /// instant instead of a fresh resolve.
  final Map<int, String> urls;

  /// A queue this long is a 500-episode anime "season"; storing all of it on
  /// every checkpoint is a lot of JSON for a list nobody will scroll after a
  /// restart. Past this, only the item being watched is kept (restore works,
  /// auto-advance picks up from the show page instead).
  static const _maxQueue = 400;

  StreamItem? get item =>
      index >= 0 && index < queue.length ? queue[index] : null;

  /// Where to pick up, as a fraction. Null when the runtime was never known
  /// (live TV, or a title that died before its duration arrived).
  double? get fraction =>
      durationMs > 0 ? (positionMs / durationMs).clamp(0.0, 1.0) : null;

  Map<String, Object?> toJson() {
    final trim = queue.length > _maxQueue;
    return {
      'queue': [
        for (final it in (trim ? [if (item != null) item!] : queue)) it.toJson()
      ],
      'index': trim ? 0 : index,
      'position_ms': positionMs,
      'duration_ms': durationMs,
      'saved_at': savedAt,
      'title': title,
      'is_show': isShow,
      if (!trim && episodes != null)
        'episodes': [
          for (final (s, e) in episodes!) [s, e]
        ],
      if (!trim && overviews != null) 'overviews': overviews,
      'iptv_url': iptvUrl,
      'urls': {
        for (final e in urls.entries)
          if (!trim || e.key == index) '${trim ? 0 : e.key}': e.value
      },
    };
  }

  static PlaybackSession? fromJson(Map<String, Object?> j) {
    final rawQueue = j['queue'];
    if (rawQueue is! List || rawQueue.isEmpty) return null;
    final queue = <StreamItem>[
      for (final r in rawQueue)
        if (r is Map) StreamItem.fromJson(Map<String, Object?>.from(r))
    ];
    if (queue.isEmpty) return null;
    final index = ((j['index'] as num?)?.toInt() ?? 0).clamp(0, queue.length - 1);

    List<(int, int)>? episodes;
    final rawEps = j['episodes'];
    if (rawEps is List) {
      episodes = [
        for (final e in rawEps)
          if (e is List && e.length >= 2)
            ((e[0] as num).toInt(), (e[1] as num).toInt())
      ];
      // A per-index list that no longer lines up with the queue would hand the
      // player the wrong season/episode for everything after the gap — which
      // is a wrong Trakt scrobble, not just a wrong label.
      if (episodes.length != queue.length) episodes = null;
    }
    List<String?>? overviews;
    final rawOv = j['overviews'];
    if (rawOv is List && rawOv.length == queue.length) {
      overviews = [for (final o in rawOv) o as String?];
    }

    return PlaybackSession(
      queue: queue,
      index: index,
      positionMs: (j['position_ms'] as num?)?.toInt() ?? 0,
      durationMs: (j['duration_ms'] as num?)?.toInt() ?? 0,
      savedAt: (j['saved_at'] as num?)?.toInt() ?? 0,
      title: j['title'] as String?,
      isShow: j['is_show'] == true,
      episodes: episodes,
      overviews: overviews,
      iptvUrl: j['iptv_url'] as String?,
      urls: {
        if (j['urls'] is Map)
          for (final e in (j['urls'] as Map).entries)
            if (int.tryParse('${e.key}') != null && '${e.value}'.isNotEmpty)
              int.parse('${e.key}'): '${e.value}',
      },
    );
  }
}

const _kSessionKey = 'player:session';

/// Beyond this the record describes a session nobody is coming back to, and
/// reopening a player on launch would read as the app doing something odd
/// rather than picking up where it left off. Local progress is saved either
/// way, so the title is still waiting in Continue Watching.
const kSessionMaxAge = Duration(hours: 12);

Future<void> savePlaybackSession(
    LibraryRepository repo, PlaybackSession session) async {
  try {
    await repo.setSetting(_kSessionKey, jsonEncode(session.toJson()));
  } catch (_) {/* a checkpoint that can't be written is not worth a crash */}
}

/// The interrupted session, or null when the last exit was a deliberate one
/// (dispose cleared it), nothing was ever playing, or it is simply too old.
Future<PlaybackSession?> readPlaybackSession(LibraryRepository repo,
    {Duration maxAge = kSessionMaxAge}) async {
  try {
    final raw = await repo.getSetting(_kSessionKey);
    if (raw == null || raw.isEmpty) return null;
    final session =
        PlaybackSession.fromJson(jsonDecode(raw) as Map<String, Object?>);
    if (session == null || session.item == null) return null;
    final age = DateTime.now().millisecondsSinceEpoch - session.savedAt;
    if (session.savedAt <= 0 || age > maxAge.inMilliseconds) {
      await clearPlaybackSession(repo);
      return null;
    }
    return session;
  } catch (_) {
    return null; // corrupt — behave as if there were nothing to restore
  }
}

Future<void> clearPlaybackSession(LibraryRepository repo) async {
  try {
    await repo.setSetting(_kSessionKey, null);
  } catch (_) {/* nothing to do about it */}
}
