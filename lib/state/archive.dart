import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show immutable, visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/db/app_database.dart';
import '../data/models/models.dart';
import '../data/sources/tmdb_service.dart';
import '../data/sources/trakt_service.dart';
import '../shared/title_keys.dart';
import '../shared/title_utils.dart';
import 'providers.dart';

/// Archive: where finished titles go.
///
/// An archived title is out of My List and Continue Watching and in the
/// Archive on My Stuff. Browse, search and Recently Watched never look at it.
/// Nothing is deleted: the favourite and every episode's progress stay put, and
/// the lists filter on read, so leaving the Archive restores them.
///
/// - **A movie** is archived exactly when it is watched. There is no second
///   flag to disagree with the first.
/// - **A show** carries a marker row, `arc:show:<titleKey>`, because "finished"
///   is a fact about what has *aired*, not only about what was watched. (The
///   existing `show:` marker cannot serve: it means "at least one episode
///   played".) See [ShowMark] for its three states.
///
/// The marker lives in `episode_progress`, so it rides the account's existing
/// `prog` sync. A namespace of its own would be rejected by any server that
/// predates it, and one rejected op fails the whole push.
@immutable
class ArchiveState {
  const ArchiveState({
    this.movies = const {},
    this.shows = const {},
    this.returned = const {},
    this.offMyList = const {},
  });

  /// `movie:<titleKey>` → when it was watched.
  final Map<String, int> movies;

  /// `show:<titleKey>` → when it was archived.
  final Map<String, int> shows;

  /// `show:<titleKey>` → when new episodes brought it back out.
  final Map<String, int> returned;

  /// Archived keys My List must hide. Not simply "everything archived": adding
  /// a title to My List *after* finishing it is a request to see it there.
  final Set<String> offMyList;

  static const empty = ArchiveState();

  bool contains(String key) =>
      movies.containsKey(key) || shows.containsKey(key);

  int? archivedAt(String key) => movies[key] ?? shows[key];

  factory ArchiveState.from(
      List<ArchiveRow> rows, Map<String, int> favoritedAt) {
    final movies = <String, int>{};
    final shows = <String, int>{};
    final returned = <String, int>{};
    for (final r in rows) {
      if (r.deleted) continue;
      if (r.key.startsWith('movie:')) {
        if (r.watched) movies[r.key] = r.updatedAt;
      } else if (r.key.startsWith(kArchivePrefix)) {
        final show = r.key.substring(kArchivePrefix.length);
        (r.watched ? shows : returned)[show] = r.updatedAt;
      }
    }
    bool hides(MapEntry<String, int> e) => (favoritedAt[e.key] ?? 0) <= e.value;
    return ArchiveState(
      movies: movies,
      shows: shows,
      returned: returned,
      offMyList: {
        for (final e in movies.entries.where(hides)) e.key,
        for (final e in shows.entries.where(hides)) e.key,
      },
    );
  }
}

/// Waits on [watchedIdsProvider] for its invalidations, not its value: every
/// path that changes watch state (player close, season editor, Trakt pull,
/// account sync) already invalidates it.
final archiveProvider = FutureProvider<ArchiveState>((ref) async {
  await ref.watch(watchedIdsProvider.future);
  await ref.watch(favoriteKeysProvider.future);
  final repo = await ref.watch(repositoryProvider.future);
  return ArchiveState.from(
      await repo.db.archiveRows(), await repo.db.favoritedAt());
});

/// Everything archived, newest first, as cards.
final archivedItemsProvider = FutureProvider<List<StreamItem>>((ref) async {
  final archive = await ref.watch(archiveProvider.future);
  final plId = ref.watch(activePlaylistProvider)?.id ?? 0;
  final idx = ref.watch(titleIndexProvider).valueOrNull;
  final entries = [...archive.movies.entries, ...archive.shows.entries]
    ..sort((a, b) => b.value.compareTo(a.value));
  return [
    for (final e in entries)
      () {
        final kind = e.key.startsWith('show:')
            ? StreamKind.series
            : StreamKind.movie;
        final title = e.key.substring(e.key.indexOf(':') + 1);
        return idx?.match(title, kind: kind) ??
            StreamItem(
                playlistId: plId, kind: kind, name: titleCase(title), url: '');
      }(),
  ];
});

/// The Trakt watchlist mirrors My List, so it hides the same titles.
final visibleTraktWatchlistProvider =
    FutureProvider<List<TraktItem>>((ref) async {
  final items = await ref.watch(traktWatchlistProvider.future);
  final off = (await ref.watch(archiveProvider.future)).offMyList;
  if (off.isEmpty) return items;
  return [
    for (final it in items)
      if (!off.contains(
          it.type == 'show' ? showKey(it.title) : movieKey(it.title)))
        it,
  ];
});

/// Is [item] visibly in My List? A finished title keeps its favourite but is
/// not in the list, so its button has to offer "add", not "remove".
bool watchInMyList(WidgetRef ref, StreamItem item) {
  final key = favKeyForItem(item);
  final id = item.id;
  final favorite = id != null
      ? ref.watch(favoriteIdsProvider
          .select((v) => v.valueOrNull?.contains(id) ?? false))
      : ref.watch(favoriteKeysProvider
          .select((v) => v.valueOrNull?.contains(key) ?? false));
  final off = ref.watch(archiveProvider
      .select((v) => v.valueOrNull?.offMyList.contains(key) ?? false));
  return favorite && !off;
}

// ---------------------------------------------------------------------------
// When is a show finished?
// ---------------------------------------------------------------------------

/// A show's marker row.
///
/// - `archived`: in the Archive.
/// - not archived, not cleared: *returned* — it was archived, then something
///   new aired. Continue Watching offers it until that is watched.
/// - `cleared`: taken out by hand. Stays out until something more is watched.
@immutable
class ShowMark {
  const ShowMark({
    required this.archived,
    required this.cleared,
    required this.through,
    required this.at,
  });
  final bool archived;
  final bool cleared;

  /// The last episode that had aired at the time, as an [episodeOrdinal].
  /// 0 means the show was archived unfinished, and new episodes of something
  /// you gave up on are not a reason to bring it back.
  final int through;
  final int at;
}

typedef EpisodeMark = ({bool watched, double fraction, int updatedAt});

/// Season and episode as one sortable number.
int episodeOrdinal(int season, int episode) => season * 10000 + episode;

enum ArchiveAction { archive, giveBack, clear }

/// What, if anything, should happen to a show's marker. Pure, so every rule
/// about "finished" is here and testable without a network.
({ArchiveAction action, int through})? decideArchive({
  required ShowMark? mark,
  required Map<int, EpisodeMark> episodes,
  required ShowAirStatus air,
}) {
  final last = air.last;
  // Specials (season 0) are not the thread of the show.
  if (last == null || last.season < 1) return null;
  final lastOrd = episodeOrdinal(last.season, last.episode);
  final lastMark = episodes[lastOrd];
  final lastSeen = lastMark?.watched ?? false;

  if (mark != null && mark.archived) {
    if (mark.through == 0 || lastOrd <= mark.through) return null;
    return (
      action: lastSeen ? ArchiveAction.archive : ArchiveAction.giveBack,
      through: lastOrd
    );
  }

  if (!lastSeen) return null;
  for (final e in episodes.entries) {
    // Watched past what TMDB says has aired: this is a different show of the
    // same name, or numbered differently. Either way we can't call it finished.
    if (e.value.watched && e.key > lastOrd) return null;
    // Still part-way through something since the finale.
    if (!e.value.watched &&
        e.value.fraction > 0.02 &&
        e.value.updatedAt > lastMark!.updatedAt) {
      return null;
    }
  }

  // Up to date with a season that is still airing is not finished: archiving
  // here would take the show out of My List every week and put it back the
  // next. A dated *next* season is a real gap, so that does archive.
  final next = air.next;
  if (next != null && next.season == last.season) {
    return mark != null && !mark.cleared
        ? (action: ArchiveAction.clear, through: 0)
        : null;
  }

  if (mark != null && mark.cleared) {
    final newest = episodes.values
        .fold(0, (int m, e) => e.updatedAt > m ? e.updatedAt : m);
    if (newest <= mark.at) return null;
  }
  return (action: ArchiveAction.archive, through: lastOrd);
}

/// Splits the portable progress table into show → ordinal → mark.
@visibleForTesting
Map<String, Map<int, EpisodeMark>> episodesByShow(
    Map<String, ({double fraction, bool watched, int updatedAt})> all) {
  final out = <String, Map<int, EpisodeMark>>{};
  for (final e in all.entries) {
    final bar = e.key.lastIndexOf('|');
    if (bar <= 0) continue;
    final m = _epSuffix.firstMatch(e.key.substring(bar + 1));
    if (m == null) continue;
    (out[e.key.substring(0, bar)] ??= {})[
        episodeOrdinal(int.parse(m.group(1)!), int.parse(m.group(2)!))] = (
      watched: e.value.watched,
      fraction: e.value.fraction,
      updatedAt: e.value.updatedAt,
    );
  }
  return out;
}

final _epSuffix = RegExp(r'^s(\d+)e(\d+)$');

// ---------------------------------------------------------------------------
// Doing it
// ---------------------------------------------------------------------------

final archiveServiceProvider = Provider<ArchiveService>(ArchiveService.new);

class ArchiveService {
  ArchiveService(this._ref);
  final Ref _ref;

  /// Shows checked per sweep. A long history is covered over several opens
  /// rather than in one burst of TMDB calls behind the first paint.
  static const _perSweep = 40;
  static const _checksKey = 'archive_checks';
  bool _sweeping = false;

  /// Re-evaluate one show, right after something about it changed here.
  Future<void> evaluate(String showTitle) async {
    try {
      final repo = await _ref.read(repositoryProvider.future);
      final tk = titleKey(showTitle);
      if (tk.isEmpty) return;
      final eps = episodesByShow(await repo.db.episodeProgressAll())[tk];
      if (eps == null) return;
      final marks = _marks(await repo.db.archiveRows());
      final tmdb = await _ref.read(tmdbServiceProvider.future);
      final air = await tmdb.airStatus(showTitle);
      if (air == null) return;
      if (await _apply(repo.db, tk, marks[tk], eps, air)) {
        _ref.invalidate(archiveProvider);
      }
    } catch (_) {/* offline or no metadata: the next sweep retries */}
  }

  /// Check every show with watched episodes, longest-unchecked first. This is
  /// what archives shows finished before Archive existed (or on Trakt), and
  /// what notices that an archived show has aired something new.
  Future<void> sweep() async {
    if (_sweeping) return;
    _sweeping = true;
    try {
      final repo = await _ref.read(repositoryProvider.future);
      final tmdb = await _ref.read(tmdbServiceProvider.future);
      if (!await tmdb.enabled) return;
      final shows = episodesByShow(await repo.db.episodeProgressAll())
        ..removeWhere((_, eps) => !eps.values.any((e) => e.watched));
      final checks = _decodeChecks(await repo.getSetting(_checksKey))
        ..removeWhere((k, _) => !shows.containsKey(k));
      final now = DateTime.now().millisecondsSinceEpoch;
      final due = [
        for (final k in shows.keys)
          if ((checks[k] ?? 0) <= now) k,
      ]..sort((a, b) => (checks[a] ?? 0).compareTo(checks[b] ?? 0));
      if (due.isEmpty) return;
      final marks = _marks(await repo.db.archiveRows());
      final idx = await _ref.read(titleIndexProvider.future);
      var changed = false;
      for (final tk in due.take(_perSweep)) {
        // The library's own name carries the year when there is one, which is
        // what tells two shows of the same name apart.
        final name = idx?.match(tk, kind: StreamKind.series)?.name ?? tk;
        final air = await tmdb.airStatus(name);
        final wait = air == null
            ? const Duration(hours: 2)
            : air.ended
                ? const Duration(days: 7)
                : const Duration(hours: 12);
        checks[tk] = now + wait.inMilliseconds;
        if (air == null) continue;
        changed |= await _apply(repo.db, tk, marks[tk], shows[tk]!, air);
      }
      await repo.setSetting(_checksKey, jsonEncode(checks));
      if (changed) _ref.invalidate(archiveProvider);
    } catch (_) {/* best effort: next open retries */} finally {
      _sweeping = false;
    }
  }

  /// Archive a show by hand, finished or not. [knownLast] is the last episode
  /// the page can see, for when TMDB can't be asked. Returns whether it will
  /// come back when new episodes air.
  Future<bool> archiveShow(String showTitle, {int knownLast = 0}) async {
    final repo = await _ref.read(repositoryProvider.future);
    final tk = titleKey(showTitle);
    ShowAirStatus? air;
    try {
      final tmdb = await _ref.read(tmdbServiceProvider.future);
      air = await tmdb
          .airStatus(showTitle)
          .timeout(const Duration(seconds: 5));
    } catch (_) {/* fall back to what the page knows */}
    final last = air?.last;
    final lastOrd = last != null && last.season > 0
        ? episodeOrdinal(last.season, last.episode)
        : knownLast;
    final eps = episodesByShow(await repo.db.episodeProgressAll())[tk];
    final finished = eps?[lastOrd]?.watched ?? false;
    await repo.db.setShowArchive('show:$tk',
        archived: true, through: finished ? lastOrd : 0);
    _ref.invalidate(archiveProvider);
    return finished;
  }

  Future<void> unarchiveShow(String showTitle) async {
    final repo = await _ref.read(repositoryProvider.future);
    await repo.db.setShowArchive(showKey(showTitle), archived: false);
    _ref.invalidate(archiveProvider);
  }

  /// Mark a movie watched (which archives it) or not, here and on Trakt.
  Future<void> setMovieWatched(StreamItem movie, bool watched) async {
    final repo = await _ref.read(repositoryProvider.future);
    final title = cleanTitle(movie.name).title;
    await repo.db.setEpisodesWatched([movieProgressKey(title)], watched);
    _ref
      ..invalidate(watchedIdsProvider)
      ..invalidate(continueWatchingProvider)
      ..invalidate(recentlyWatchedProvider)
      ..invalidate(progressFractionsProvider)
      ..invalidate(titleProgressProvider);
    // The local change never waits on, or fails with, Trakt.
    unawaited(() async {
      try {
        final trakt = await _ref.read(traktServiceProvider.future);
        await trakt.setMovieWatched(title,
            year: statedYear(movie.name), watched: watched);
      } catch (_) {/* queued by the service when it matters */}
    }());
  }

  Future<bool> _apply(AppDatabase db, String tk, ShowMark? mark,
      Map<int, EpisodeMark> eps, ShowAirStatus air) async {
    final d = decideArchive(mark: mark, episodes: eps, air: air);
    if (d == null) return false;
    await db.setShowArchive(
      'show:$tk',
      archived: d.action == ArchiveAction.archive,
      returned: d.action == ArchiveAction.giveBack,
      through: d.through,
    );
    return true;
  }

  static Map<String, ShowMark> _marks(List<ArchiveRow> rows) => {
        for (final r in rows)
          if (r.key.startsWith('${kArchivePrefix}show:'))
            r.key.substring(kArchivePrefix.length + 5): ShowMark(
              archived: r.watched && !r.deleted,
              cleared: r.deleted,
              through: r.position,
              at: r.updatedAt,
            ),
      };

  static Map<String, int> _decodeChecks(String? raw) {
    if (raw == null || raw.isEmpty) return {};
    try {
      return (jsonDecode(raw) as Map<String, dynamic>)
          .map((k, v) => MapEntry(k, (v as num).toInt()));
    } catch (_) {
      return {};
    }
  }
}
