import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' hide Category;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/db/app_database.dart';
import '../data/models/models.dart';
import '../data/repositories/library_repository.dart';
import '../data/sources/realdebrid_service.dart';
import '../data/sources/tmdb_service.dart';
import '../data/sources/trakt_service.dart';
import '../data/title_index.dart';
import '../shared/title_utils.dart';
import 'archive.dart';

/// Database + repository singletons.
final databaseProvider =
    FutureProvider<AppDatabase>((ref) => AppDatabase.open());

final repositoryProvider = FutureProvider<LibraryRepository>((ref) async {
  final db = await ref.watch(databaseProvider.future);
  return LibraryRepository(db);
});

/// All configured sources.
final playlistsProvider = FutureProvider<List<Playlist>>((ref) async {
  final repo = await ref.watch(repositoryProvider.future);
  return repo.playlists();
});

/// Whether this setup has any REAL IPTV source. False for the debrid-only
/// placeholder ([kDebridSentinelUrl]) that Add Source creates so the rest of
/// the app has a source id to key on.
///
/// This is the "Debrid first, IPTV second" switch: when false, everything
/// IPTV-flavoured — the Live and Sports tabs, the Live Now rail, the library
/// sample rows — is not merely empty but *absent*, and none of its providers
/// are ever subscribed. A debrid-only account pays zero IPTV cost.
///
/// Defaults to true only while the playlist list is still loading, which the
/// boot router already waits out before showing the shell — so the shell
/// never actually sees the placeholder value and tabs never flicker.
final hasIptvProvider = Provider<bool>((ref) {
  final lists = ref.watch(playlistsProvider).valueOrNull;
  if (lists == null) return true;
  return lists.any((p) => !isDebridSentinel(p));
});

/// Currently selected source + content kind (live / movie / series).
final activePlaylistProvider = StateProvider<Playlist?>((ref) => null);
final selectedKindProvider =
    StateProvider<StreamKind>((ref) => StreamKind.live);

/// Categories for the active source + kind.
final categoriesProvider =
    FutureProvider.autoDispose<List<Category>>((ref) async {
  final repo = await ref.watch(repositoryProvider.future);
  final pl = ref.watch(activePlaylistProvider);
  final kind = ref.watch(selectedKindProvider);
  if (pl?.id == null) return [];
  return repo.categories(pl!.id!, kind);
});

/// The category the user is browsing (null = first/all).
final selectedCategoryProvider = StateProvider<Category?>((ref) => null);

/// Names of pinned categories for the active source + kind.
final pinnedCategoriesProvider =
    FutureProvider.autoDispose<Set<String>>((ref) async {
  final repo = await ref.watch(repositoryProvider.future);
  final pl = ref.watch(activePlaylistProvider);
  final kind = ref.watch(selectedKindProvider);
  if (pl?.id == null) return {};
  return (await repo.pinnedCategories(pl!, kind)).toSet();
});

/// Sentinel category that surfaces the user's favorites of the selected kind
/// at the top of the sidebar (e.g. favorited live channels).
const kFavoritesCategory = '★ My Favorites';

/// Categories with the favorites pseudo-category first, then pinned ones,
/// then the rest — drives the sidebar.
final orderedCategoriesProvider =
    FutureProvider.autoDispose<List<Category>>((ref) async {
  final cats = await ref.watch(categoriesProvider.future);
  final pinned = await ref.watch(pinnedCategoriesProvider.future);
  final pinnedList = cats.where((c) => pinned.contains(c.name)).toList();
  final rest = cats.where((c) => !pinned.contains(c.name)).toList();
  // Favorites-of-kind pseudo-category (only when non-empty).
  final favs = <Category>[];
  final pl = ref.watch(activePlaylistProvider);
  if (pl?.id != null) {
    ref.watch(favoriteIdsProvider); // re-run when favorites change
    final repo = await ref.watch(repositoryProvider.future);
    final kind = ref.watch(selectedKindProvider);
    final list = await repo.favoritesByKind(pl!.id!, kind);
    if (list.isNotEmpty) {
      favs.add(Category(
        id: '${pl.id}:${kind.name}:$kFavoritesCategory',
        playlistId: pl.id!,
        kind: kind,
        name: kFavoritesCategory,
        count: list.length,
      ));
    }
  }
  return [...favs, ...pinnedList, ...rest];
});

/// Persisted, resizable Live-TV sidebar width.
class SidebarWidthNotifier extends StateNotifier<double> {
  SidebarWidthNotifier(this.ref) : super(248) {
    _load();
  }
  final Ref ref;
  static const minW = 170.0;
  static const maxW = 560.0;

  Future<void> _load() async {
    final repo = await ref.read(repositoryProvider.future);
    final v = double.tryParse(await repo.getSetting('sidebar_width') ?? '');
    if (v != null) state = v.clamp(minW, maxW);
  }

  void update(double w) => state = w.clamp(minW, maxW);

  Future<void> persist() async {
    final repo = await ref.read(repositoryProvider.future);
    await repo.setSetting('sidebar_width', state.toStringAsFixed(0));
  }
}

final sidebarWidthProvider =
    StateNotifierProvider<SidebarWidthNotifier, double>(
        (ref) => SidebarWidthNotifier(ref));

/// Master-search results grouped by kind (live first). Drives the global search.
class GroupedResults {
  final List<StreamItem> live;
  final List<StreamItem> movies;
  final List<StreamItem> series;
  const GroupedResults(this.live, this.movies, this.series);
  bool get isEmpty => live.isEmpty && movies.isEmpty && series.isEmpty;
}

/// A standalone 4-digit year token (not part of a longer number), used to keep
/// same-titled films of different years distinct in search dedupe/ordering.
final _searchYearTok = RegExp(r'(?<![0-9])(?:19|20)\d{2}(?![0-9])');

final groupedSearchProvider =
    FutureProvider.autoDispose<GroupedResults>((ref) async {
  final repo = await ref.watch(repositoryProvider.future);
  final pl = ref.watch(activePlaylistProvider);
  final q = ref.watch(searchQueryProvider).trim();
  if (pl?.id == null || q.length < 2) {
    return const GroupedResults([], [], []);
  }
  final plId = pl!.id!;
  // Search each kind independently. A single blended query shares one 200-row
  // cap, and IPTV libraries are overwhelmingly live channels — so a common
  // token fills every slot with live matches and movies/series never surface.
  // Per-kind queries guarantee each rail gets its own budget. TMDB multi
  // search runs alongside (short-timeout, session-cached) so debrid-playable
  // titles the library lacks appear too.
  final tmdbEnabled = await ref.watch(tmdbEnabledProvider.future);
  final results = await Future.wait([
    repo.search(playlistId: plId, kind: StreamKind.live, query: q, limit: 60),
    repo.search(playlistId: plId, kind: StreamKind.movie, query: q, limit: 60),
    repo.search(playlistId: plId, kind: StreamKind.series, query: q, limit: 60),
    if (tmdbEnabled)
      ref
          .watch(tmdbServiceProvider.future)
          .then((svc) => svc.searchTitles(q))
          .catchError((Object _) => const <TmdbItem>[])
    else
      Future.value(const <TmdbItem>[]),
  ]);
  final live = results[0] as List<StreamItem>;
  final movies = results[1] as List<StreamItem>;
  final series = results[2] as List<StreamItem>;
  final tmdb = results[3] as List<TmdbItem>;

  // One card per title: IPTV libraries carry the same movie/show in many
  // languages and qualities, which read as confusing duplicates. Group by
  // normalized title, keep the English-preferred entry, and enrich it with
  // TMDB art when we have it. Live channels stay un-deduped — their variants
  // (HD/FHD/regional feeds) are meaningfully different.
  var rdOn = false;
  try {
    rdOn = await ref.read(rdEnabledProvider.future);
  } catch (_) {}

  // Release year embedded in the raw provider name (last plausible 19xx/20xx
  // token). cleanTitle strips "- 2026"/"(2026)" from the display title, so
  // without this a 2026 release normalises to the same key as an older namesake
  // and the dedupe collapses it onto that card — the exact reason searching
  // "backrooms"/"obsession" hid the current film until the year was typed.
  int yearOf(String name) {
    var y = 0;
    for (final m in _searchYearTok.allMatches(name)) {
      final v = int.parse(m.group(0)!);
      if (v >= 1900 && v <= 2100) y = v; // last plausible year wins
    }
    return y;
  }

  List<StreamItem> dedupe(List<StreamItem> items) {
    final byKey = <String, List<StreamItem>>{};
    final order = <String>[];
    for (final it in items) {
      var key = TitleIndex.normalize(it.name);
      if (key.isEmpty) key = it.name.toLowerCase();
      final y = yearOf(it.name);
      if (y != 0) key = '$key|$y'; // keep different-year films apart
      (byKey[key] ??= (() {
        order.add(key);
        return <StreamItem>[];
      })())
          .add(it);
    }
    return [
      for (final key in order)
        LibraryRepository.preferEnglish(byKey[key]!) ?? byKey[key]!.first,
    ];
  }

  var outMovies = dedupe(movies);
  var outSeries = dedupe(series);

  if (tmdb.isNotEmpty) {
    final movieKeys = {for (final m in outMovies) TitleIndex.normalize(m.name)};
    final seriesKeys = {
      for (final s in outSeries) TitleIndex.normalize(s.name)
    };
    StreamItem enrich(StreamItem it, TmdbItem t) =>
        it.copyWith(logo: t.poster ?? t.backdrop ?? it.logo, rating: t.rating);
    for (final t in tmdb) {
      final key = TitleIndex.normalize(t.title);
      if (key.isEmpty) continue;
      final keys = t.isShow ? seriesKeys : movieKeys;
      final list = t.isShow ? outSeries : outMovies;
      final at = list.indexWhere((e) => TitleIndex.normalize(e.name) == key);
      if (at >= 0) {
        list[at] = enrich(list[at], t); // library entry, better art
      } else if (rdOn && keys.add(key)) {
        // Not in the library — one debrid-playable entry, Stremio-style.
        list.add(StreamItem(
          playlistId: plId,
          kind: t.isShow ? StreamKind.series : StreamKind.movie,
          name: t.title,
          logo: t.poster ?? t.backdrop,
          url: '',
          rating: t.rating,
        ));
      }
    }
  }

  // Order each rail by how well the title matches what was typed, then newest
  // release first — so "backrooms" leads with the 2026 film instead of burying
  // it in a decade of same-named horror. Stable within a tier (source order).
  //
  // The relevance key drops a leading article AND a trailing year, so "The
  // Backrooms (2026)" scores as the SAME title as a query for "backrooms"
  // (rank 0) rather than a weak substring match — otherwise the exact film
  // the user wants sorts below unrelated "…Backrooms…" entries and off-screen.
  String coreKey(String s) {
    var k = TitleIndex.normalize(s);
    if (k.startsWith('the') && k.length > 3) k = k.substring(3);
    return k.replaceFirst(RegExp(r'(?:19|20)\d{2}$'), '');
  }

  final qk = coreKey(q);
  List<StreamItem> ordered(List<StreamItem> l) {
    int rel(StreamItem it) {
      final n = coreKey(it.name);
      if (qk.isEmpty) return 3;
      if (n == qk) return 0;
      if (n.startsWith(qk)) return 1;
      if (n.contains(qk)) return 2;
      return 3;
    }

    final w = [for (var i = 0; i < l.length; i++) (i, l[i])];
    w.sort((a, b) {
      final r = rel(a.$2).compareTo(rel(b.$2));
      if (r != 0) return r;
      final y = yearOf(b.$2.name).compareTo(yearOf(a.$2.name)); // newest first
      return y != 0 ? y : a.$1.compareTo(b.$1);
    });
    return [for (final e in w) e.$2];
  }

  return GroupedResults(live, ordered(outMovies), ordered(outSeries));
});

// ---------------------------------------------------------------------------
// In-memory title index
// ---------------------------------------------------------------------------

/// Bumped after a playlist re-sync so the index rebuilds over the new rows.
final titleIndexRevProvider = StateProvider<int>((ref) => 0);

/// The active source's movie/series titles, indexed in memory. ONE query to
/// build; every discovery row / Trakt reconciliation matches against this
/// instead of firing hundreds of serial LIKE scans at SQLite (which also
/// queue behind a running playlist re-sync on sqflite's single connection).
final titleIndexProvider = FutureProvider<TitleIndex?>((ref) async {
  ref.watch(titleIndexRevProvider);
  final repo = await ref.watch(repositoryProvider.future);
  final pl = ref.watch(activePlaylistProvider);
  if (pl?.id == null) return null;
  // Yield briefly before the VOD scan: this provider is (indirectly) triggered
  // by the very first home build, and sqflite serializes all queries through
  // one connection — without the pause, the big scan lands in the queue AHEAD
  // of the tiny `home:snap:*` reads that first paint depends on, stalling the
  // "instant" snapshot path behind it on slow TV-box storage.
  await Future<void>.delayed(const Duration(milliseconds: 350));
  // Folded from a chunked cursor rather than one giant read: see
  // [AppDatabase.vodItemsStream] for why the single-message version killed
  // low-memory TV boxes outright.
  var cancelled = false;
  ref.onDispose(() => cancelled = true);
  return TitleIndex.buildFrom(pl!.id!, repo.vodItemsStream(pl.id!),
      isCancelled: () => cancelled);
});

// ---------------------------------------------------------------------------
// Home feed
// ---------------------------------------------------------------------------

String encodeStreamItems(List<StreamItem> items) =>
    jsonEncode([for (final it in items) it.toJson()]);

List<StreamItem> decodeStreamItems(String raw) => [
      for (final j in jsonDecode(raw) as List)
        StreamItem.fromJson(Map<String, Object?>.from(j as Map)),
    ];

/// Stale-while-revalidate disk snapshot for a computed home row.
///
/// The last computed row is persisted in app_settings; on the next app open it
/// paints IMMEDIATELY (one tiny key read — no network, no title matching),
/// while [compute] re-derives the row in the background and re-emits only if
/// something actually changed. This is what makes home content appear the
/// moment the app opens instead of minutes later.
Future<List<StreamItem>> snapshotStreamRow(
  Ref ref,
  String key,
  Future<List<StreamItem>> Function() compute,
) async {
  final repo = await ref.watch(repositoryProvider.future);
  final raw = await repo.getSetting(key);
  if (raw != null && raw.isNotEmpty) {
    List<StreamItem>? cached;
    try {
      cached = decodeStreamItems(raw);
    } catch (_) {
      cached = null; // corrupt — recompute below
    }
    if (cached != null) {
      unawaited(() async {
        try {
          final fresh = await compute();
          if (fresh.isEmpty) return; // keep last good snapshot
          final enc = encodeStreamItems(fresh);
          if (enc == raw) return;
          await repo.setSetting(key, enc);
          ref.invalidateSelf(); // re-emit with the fresh row
        } catch (_) {/* offline — snapshot stays */}
      }());
      return cached;
    }
  }
  final fresh = await compute();
  if (fresh.isNotEmpty) {
    try {
      await repo.setSetting(key, encodeStreamItems(fresh));
    } catch (_) {/* non-fatal */}
  }
  return fresh;
}

/// Featured banner = movies trending THIS WEEK, matched to the library (or
/// kept as debrid-playable picks when Real-Debrid is on). TMDB weekly trending
/// when a key is set (backdrop art for the hero), otherwise Trakt trending;
/// finally the library's own featured picks. Snapshot-backed: paints instantly
/// on reopen, refreshes in the background.
final featuredProvider = FutureProvider<List<StreamItem>>((ref) async {
  final repo = await ref.watch(repositoryProvider.future);
  final pl = ref.watch(activePlaylistProvider);
  if (pl?.id == null) return [];
  final plId = pl!.id!;

  Future<List<StreamItem>> computeRow() async {
    final idx = await ref.read(titleIndexProvider.future);
    var rdOn = false;
    try {
      rdOn = await ref.read(rdEnabledProvider.future);
    } catch (_) {}

    List<StreamItem> match(List<(String title, String? art)> trending) {
      final picks = <StreamItem>[];
      final seenIds = <int>{};
      final seenNames = <String>{};
      for (final (title, art) in trending) {
        final m = idx?.match(title, kind: StreamKind.movie);
        if (m?.id != null && seenIds.add(m!.id!)) {
          // Prefer a wide TMDB backdrop for the cinematic hero.
          picks.add(m.copyWith(logo: art ?? m.logo));
        } else if (m == null &&
            rdOn &&
            art != null &&
            seenNames.add(title.toLowerCase())) {
          // Not in the IPTV library but Real-Debrid can play it — keep it,
          // Stremio-style, instead of silently shrinking the hero deck.
          picks.add(StreamItem(
              playlistId: plId,
              kind: StreamKind.movie,
              name: title,
              logo: art,
              url: ''));
        }
        if (picks.length >= 10) break;
      }
      return picks;
    }

    // TMDB weekly trending (best: gives backdrops).
    try {
      if (await ref.read(tmdbEnabledProvider.future)) {
        final svc = await ref.read(tmdbServiceProvider.future);
        final picks = match([
          for (final t in await svc.trendingMoviesWeek()) (t.title, t.backdrop),
        ]);
        if (picks.isNotEmpty) return picks;
      }
    } catch (_) {/* fall through */}

    // Trakt trending (works with the embedded key, no user setup).
    try {
      final svc = await ref.read(traktServiceProvider.future);
      final picks = match([
        for (final t in await svc.trendingMovies(limit: 30)) (t.title, null),
      ]);
      // Only use these if some carry art — otherwise fall through to the pure
      // IPTV featured set below rather than returning an artless (blank) hero.
      final withArt = picks.where((m) => m.logo != null).toList();
      if (withArt.isNotEmpty) return withArt;
    } catch (_) {/* fall through */}

    // Final fallback: the source's own IPTV library — always available offline.
    return repo.featured(plId);
  }

  return snapshotStreamRow(ref, 'home:snap:$plId:featured', computeRow);
});

/// Bumped when the user dismisses a Continue Watching entry so the row
/// recomputes immediately.
final cwHiddenRevProvider = StateProvider<int>((ref) => 0);

/// Stable dismiss-key for a Continue Watching entry. Series key on the show
/// title (an episode-derived row and the library's series entry must dismiss
/// together); everything else keys on the stream url, which survives the id
/// reassignment of a playlist re-sync.
/// Keyed on the normalized TITLE (not the stream url) so the same movie in
/// several languages/qualities collapses to ONE Continue Watching card — two
/// url-keyed variants was what showed two dismiss ✕s — and dismissing hides
/// every variant of that title.
String cwDismissKey(StreamItem item) => cwKeyForTitle(item.name, item.kind);

/// The same key from a bare title — so a Trakt entry ("Breaking Bad") and the
/// library row it corresponds to ("EN - Breaking Bad (2008) FHD") land on one
/// key without needing a StreamItem to exist first. Since v5 this is the
/// canonical watch-state alphabet ([showProgressKey]/[movieProgressKey]), so
/// dismissals live in the same key space as progress and favorites.
String cwKeyForTitle(String name, StreamKind kind) {
  final key = kind == StreamKind.series
      ? showProgressKey(name)
      : movieProgressKey(name);
  // titleKey('') fallback: never let two unparseable names collide on ':'.
  return key.endsWith(':') ? '$key${name.toLowerCase()}' : key;
}

/// How many Continue Watching entries a home/My Stuff rail shows. Trakt's
/// streaming-service integrations can take an account's in-progress list past
/// a hundred titles; a rail that long is neither browsable nor cheap. The rest
/// stay one tap away on the dedicated Continue Watching page.
const kContinueWatchingRailLimit = 20;

/// key → dismissed-at ms. Kept as a map (not a set) so replaying something
/// after dismissing it resurfaces the row — newer activity wins.
Future<Map<String, int>> loadCwHidden(LibraryRepository repo) async {
  try {
    final raw = await repo.getSetting('cw_hidden');
    if (raw == null || raw.isEmpty) return {};
    return (jsonDecode(raw) as Map<String, dynamic>)
        .map((k, v) => MapEntry(k, (v as num).toInt()));
  } catch (_) {
    return {};
  }
}

/// Hide an entry from Continue Watching WITHOUT touching tracked progress —
/// resume points, watched flags and Trakt state all stay intact.
Future<void> dismissFromContinueWatching(
    WidgetRef ref, StreamItem item) async {
  final repo = await ref.read(repositoryProvider.future);
  // Journaled per-key (ns=cwh) so dismissals sync; the blob is local-only.
  await repo.db.dismissCw(
      cwDismissKey(item), DateTime.now().millisecondsSinceEpoch);
  ref.read(cwHiddenRevProvider.notifier).state++;
  ref.invalidate(continueWatchingProvider);
}

/// Continue Watching: local activity paints IMMEDIATELY (it's the source of
/// truth for this device) — stream-backed items from the progress table plus
/// one entry per show derived from per-episode progress (an episode mid-watch
/// resumes it; a recently finished one surfaces the show for "up next").
/// Trakt's cross-device resume items append from the last known snapshot and
/// re-derive in the background (memory-matched via the title index — no SQL).
/// Dismissed entries stay hidden until newer activity resurfaces them.
final continueWatchingProvider = FutureProvider<List<StreamItem>>((ref) async {
  final repo = await ref.watch(repositoryProvider.future);
  final pl = ref.watch(activePlaylistProvider);
  if (pl?.id == null) return [];
  final plId = pl!.id!;
  ref.watch(cwHiddenRevProvider);
  final hidden = await loadCwHidden(repo);
  final archive = await ref.watch(archiveProvider.future);
  // valueOrNull: never gate the row on the index build — show entries render
  // as synthetic items first and upgrade to library entries (with art) when
  // the index lands, since watching it re-runs this provider.
  final idx = ref.watch(titleIndexProvider).valueOrNull;

  final localMovies = await repo.continueWatching(plId);
  final ts = await repo.db.progressTimestamps();

  // One row per show from per-episode progress, newest activity first. The
  // same table also carries `movie:<title>` rows — local progress for movies
  // with NO library stream row (debrid-only titles), which previously wrote
  // nothing anywhere and so never appeared here at all.
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  const recentFinishWindowMs = 30 * 24 * 3600 * 1000;
  final eps = await repo.db.episodeProgressAll();
  final byShow = <String, int>{}; // show title (from ep_key) → latest ms
  final byMovie = <String, int>{}; // debrid-only movie title → latest ms
  eps.forEach((key, p) {
    final inProgress = !p.watched && p.fraction > 0.02 && p.fraction < 0.97;
    final recentFinish =
        p.watched && nowMs - p.updatedAt < recentFinishWindowMs;
    if (key.startsWith('movie:')) {
      if (!inProgress) return; // finished movies don't need a CW card
      final title = key.substring(6);
      if (title.isEmpty) return;
      if (p.updatedAt > (byMovie[title] ?? -1)) byMovie[title] = p.updatedAt;
      return;
    }
    final bar = key.lastIndexOf('|');
    if (bar <= 0) return;
    final title = key.substring(0, bar);
    if (!inProgress && !recentFinish) return;
    // An archived show has nothing "up next" to offer. Being part-way through
    // an episode again (a rewatch) still counts — see `add` below.
    if (!inProgress && archive.shows.containsKey('show:$title')) return;
    if (p.updatedAt > (byShow[title] ?? -1)) byShow[title] = p.updatedAt;
  });
  // Artwork the library gave these titles last time. The index takes seconds to
  // build on a big library, and without this every launch drew the row with
  // no thumbnails (or a different picture) until it landed.
  final artKey = 'home:snap:$plId:cw_art';
  final artRaw = await repo.getSetting(artKey);
  var lastArt = const <String, String>{};
  try {
    if (artRaw != null) {
      lastArt = Map<String, String>.from(jsonDecode(artRaw) as Map);
    }
  } catch (_) {/* corrupt — rewritten below */}
  // ep_key titles are stored lowercase; title-case the synthetic fallback so
  // the card doesn't read as "breaking bad" while the index is still building.
  String titleCase(String s) => s
      .split(' ')
      .map((w) => w.isEmpty ? w : '${w[0].toUpperCase()}${w.substring(1)}')
      .join(' ');
  // Archived shows with new episodes: back on the rail even if the last play
  // was long enough ago that the window above has dropped them.
  archive.returned.forEach((key, at) {
    final title = key.substring('show:'.length);
    if (at > (byShow[title] ?? -1)) byShow[title] = at;
  });
  final showEntries = <(StreamItem, int)>[
    for (final e in byShow.entries)
      (
        idx?.match(e.key, kind: StreamKind.series) ??
            StreamItem(
                playlistId: plId,
                kind: StreamKind.series,
                name: titleCase(e.key),
                logo: idx == null ? lastArt[e.key] : null,
                url: ''),
        e.value,
      ),
  ];
  final movieEntries = <(StreamItem, int)>[
    for (final e in byMovie.entries)
      (
        idx?.match(e.key, kind: StreamKind.movie) ??
            StreamItem(
                playlistId: plId,
                kind: StreamKind.movie,
                name: titleCase(e.key),
                logo: idx == null ? lastArt['movie:${e.key}'] : null,
                url: ''),
        e.value,
      ),
  ];
  if (idx != null) {
    final art = jsonEncode({
      for (final (i, title) in byShow.keys.indexed)
        if (showEntries[i].$1.logo?.isNotEmpty ?? false)
          title: showEntries[i].$1.logo,
      for (final (i, title) in byMovie.keys.indexed)
        if (movieEntries[i].$1.logo?.isNotEmpty ?? false)
          'movie:$title': movieEntries[i].$1.logo,
    });
    if (art != artRaw) await repo.setSetting(artKey, art);
  }

  final combined = <(StreamItem, int)>[
    for (final m in localMovies) (m, m.id != null ? (ts[m.id] ?? 0) : 0),
    ...showEntries,
    ...movieEntries,
  ]..sort((a, b) => b.$2.compareTo(a.$2));

  final result = <StreamItem>[];
  final seenKeys = <String>{};
  void add(StreamItem it, int at) {
    final key = cwDismissKey(it);
    final hiddenAt = hidden[key];
    if (hiddenAt != null && at <= hiddenAt) return; // dismissed, no new play
    final archivedAt = archive.archivedAt(key);
    if (archivedAt != null && at <= archivedAt) return; // finished
    if (seenKeys.add(key)) result.add(it);
  }

  for (final (it, at) in combined) {
    add(it, at);
  }

  // Keys from LOCAL activity ONLY — the background Trakt merge is computed
  // against this, never against `result` (which also holds the snapshot
  // extras below). Basing it on `result` made the merge oscillate — it wrote
  // [] (extras already in result), invalidated, recomputed with them gone,
  // wrote them back, invalidated… forever. That was the flicker.
  final baseKeys = Set<String>.of(seenKeys);

  final extrasKey = 'home:snap:$plId:cw_extras';
  final raw = await repo.getSetting(extrasKey);
  if (raw != null && raw.isNotEmpty) {
    try {
      for (final it in decodeStreamItems(raw)) {
        add(it, 0); // cross-device rows: any dismissal wins until replayed
      }
    } catch (_) {/* corrupt snapshot — background refresh rewrites it */}
  }

  unawaited(() async {
    try {
      if (!await ref.read(traktConnectedProvider.future)) return;
      final svc = await ref.read(traktServiceProvider.future);
      final index = await ref.read(titleIndexProvider.future);
      if (index == null) return;
      // Shows: seed Trakt's in-progress episodes into the LOCAL episode_progress
      // table so they surface through the same "one card per show" path as
      // on-device activity (accurate resume point, and persistent across a
      // reinstall since relinking re-seeds). A re-emit below picks them up.
      final seeded = await svc.hydrateEpisodeProgress();
      // Movies: cross-device resume points the library carries but this device
      // hasn't touched — matched movie-only so a title shared with a show can't
      // cross-wire. Shows are handled above, not here.
      final playback = await svc.playback();
      final extras = <StreamItem>[];
      final xKeys = <String>{};
      for (final p in playback.take(kContinueWatchingRailLimit)) {
        if (p.isShow) continue;
        final hit = index.match(p.item.title, kind: StreamKind.movie);
        if (hit == null) continue;
        final key = cwDismissKey(hit);
        // Skip anything already shown from local activity, and de-dupe the
        // extras themselves. Deterministic → this settles after one write.
        if (baseKeys.contains(key) || !xKeys.add(key)) continue;
        extras.add(hit);
      }
      final enc = encodeStreamItems(extras);
      if (enc != raw) await repo.setSetting(extrasKey, enc);

      // Record which entries Trakt attributes to an outside streaming service
      // so the UI can shelve them separately. Written as a key set in the same
      // key space as dismissal, so it matches whether an entry ended up as a
      // library row or a synthetic one.
      final extEnc = _encodeExternal(playback);
      final extOld = await repo.getSetting(_cwExternalKey(plId));
      if (extEnc != extOld) await repo.setSetting(_cwExternalKey(plId), extEnc);

      // Re-emit if movie extras changed OR we seeded new show progress (the
      // seeded rows are read from episode_progress on the next build). Both are
      // deterministic, so this settles after one pass — no flicker loop.
      if (enc != raw || seeded || extEnc != extOld) ref.invalidateSelf();
    } catch (_) {/* offline / not connected — local list already shown */}
  }());
  return result;
});

String _cwExternalKey(int plId) => 'home:snap:$plId:cw_external';

/// Canonical (sorted) encoding of the externally-sourced resume points, so the
/// byte-compare that guards the write only fires on a real change.
String _encodeExternal(List<TraktPlayback> playback) {
  final keys = <String>{};
  final labels = <String, int>{};
  for (final p in playback) {
    if (!p.isExternal) continue;
    keys.add(cwKeyForTitle(
        p.item.title, p.isShow ? StreamKind.series : StreamKind.movie));
    final l = p.source!;
    labels[l] = (labels[l] ?? 0) + 1;
  }
  if (keys.isEmpty) return '';
  // The commonest source names the section ("Continue on Netflix").
  final label = (labels.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value)))
      .first
      .key;
  return jsonEncode({'label': label, 'keys': keys.toList()..sort()});
}

/// Continue Watching, split into what you watched *here* and what an outside
/// service (Trakt's Netflix integration and friends) synced in.
///
/// Trakt's documented playback payload carries no provider field, so on most
/// accounts `external` is empty and `own` is simply the whole list — the split
/// lights up on its own if and when Trakt tags those rows. Either way the
/// rails cap at [kContinueWatchingRailLimit]; the full list lives on the
/// dedicated Continue Watching page.
typedef ContinueWatchingSplit = ({
  List<StreamItem> own,
  List<StreamItem> external,
  String? externalLabel,
});

final continueWatchingSplitProvider =
    FutureProvider<ContinueWatchingSplit>((ref) async {
  final all = await ref.watch(continueWatchingProvider.future);
  final pl = ref.watch(activePlaylistProvider);
  if (pl?.id == null || all.isEmpty) {
    return (own: all, external: const <StreamItem>[], externalLabel: null);
  }
  final repo = await ref.watch(repositoryProvider.future);
  final raw = await repo.getSetting(_cwExternalKey(pl!.id!));
  if (raw == null || raw.isEmpty) {
    return (own: all, external: const <StreamItem>[], externalLabel: null);
  }
  Set<String> keys;
  String? label;
  try {
    final m = jsonDecode(raw) as Map<String, dynamic>;
    label = m['label'] as String?;
    keys = {for (final k in (m['keys'] as List? ?? const [])) '$k'};
  } catch (_) {
    return (own: all, external: const <StreamItem>[], externalLabel: null);
  }
  if (keys.isEmpty) {
    return (own: all, external: const <StreamItem>[], externalLabel: null);
  }
  final own = <StreamItem>[];
  final external = <StreamItem>[];
  for (final it in all) {
    (keys.contains(cwDismissKey(it)) ? external : own).add(it);
  }
  return (own: own, external: external, externalLabel: label);
});

/// Set of library item ids the user has watched — locally and (synced once an
/// hour, or immediately after the app-open Trakt refresh finds changes) from
/// Trakt's watched history. Drives the "seen" check on posters.
final watchedIdsProvider = FutureProvider<Set<int>>((ref) async {
  final repo = await ref.watch(repositoryProvider.future);
  final pl = ref.watch(activePlaylistProvider);
  if (pl?.id == null) return {};

  // Return the locally-known "seen" set IMMEDIATELY so the marks paint on the
  // first frame. The Trakt reconciliation (title-matching 300 entries) runs in
  // the BACKGROUND against the in-memory index — zero SQL reads, one batched
  // write — and re-invalidates this provider when it lands.
  final local = await repo.watchedIds(pl!.id!);
  final last =
      int.tryParse(await repo.getSetting('trakt_watched_sync_at') ?? '') ?? 0;
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  if (nowMs - last > 3600 * 1000) {
    unawaited(() async {
      try {
        if (!await ref.read(traktConnectedProvider.future)) return;
        final svc = await ref.read(traktServiceProvider.future);
        final idx = await ref.read(titleIndexProvider.future);
        if (idx == null) return;
        // Portable keys, derived from the LIBRARY row's name (not Trakt's)
        // so the key matches what the ingest wrote to streams.title_key.
        final toMark = <String, int>{};
        final favKeys = await repo.favoriteKeys();
        for (final w in (await svc.watchedMovies()).take(1000)) {
          final hit = idx.match(w.title, kind: StreamKind.movie);
          // Watched takes a film out of My List, so having seen the 1984
          // "Dune" must not count for a library that only has the 2021 one.
          if (hit != null &&
              !idx
                  .matches(w.title, kind: StreamKind.movie)
                  .any((m) => yearsAgree(statedYear(m.name), w.year))) {
            continue;
          }
          if (hit?.id != null) {
            if (!local.contains(hit!.id)) {
              toMark[movieProgressKey(hit.name)] = w.watchedAt;
            }
          } else if (favKeys.contains(movieProgressKey(w.title))) {
            // On My List without a library row: still has to leave it.
            toMark[movieProgressKey(w.title)] = w.watchedAt;
          }
        }
        for (final w in (await svc.watchedShows()).take(1000)) {
          final hit = idx.match(w.title, kind: StreamKind.series);
          if (hit?.id != null && !local.contains(hit!.id)) {
            toMark[showProgressKey(hit.name)] = w.watchedAt;
          }
        }
        // Trakt-derived: never enters the sync outbox (Trakt already reaches
        // every device on the account).
        final changed = await repo.db.applyTraktWatched(toMark);
        await repo.setSetting('trakt_watched_sync_at', '$nowMs');
        if (changed) {
          ref.invalidateSelf(); // re-read with the freshly-marked ids
        }
      } catch (_) {/* best effort — keep the local set */}
    }());
  }
  return local;
});

/// stream id → watched fraction (0..1). Local progress paints immediately,
/// overlaid with the last known Trakt cross-device resume points; the Trakt
/// overlay re-derives in the background (memory-matched) and re-emits on
/// change — so partial progress shows no matter where you watched, without
/// ever gating the home paint on the network.
final progressFractionsProvider = FutureProvider<Map<int, double>>((ref) async {
  final repo = await ref.watch(repositoryProvider.future);
  final map = await repo.progressFractions();
  final pl = ref.watch(activePlaylistProvider);
  if (pl?.id == null) return map;
  final plId = pl!.id!;

  final extrasKey = 'home:snap:$plId:progress_extras';
  final raw = await repo.getSetting(extrasKey);
  if (raw != null && raw.isNotEmpty) {
    try {
      (jsonDecode(raw) as Map<String, dynamic>).forEach((k, v) {
        final id = int.tryParse(k);
        if (id != null && v is num && !map.containsKey(id)) {
          map[id] = v.toDouble().clamp(0.0, 1.0);
        }
      });
    } catch (_) {/* corrupt snapshot — background refresh rewrites it */}
  }

  unawaited(() async {
    try {
      if (!await ref.read(traktConnectedProvider.future)) return;
      final svc = await ref.read(traktServiceProvider.future);
      final idx = await ref.read(titleIndexProvider.future);
      if (idx == null) return;
      final extras = <String, double>{};
      for (final p in (await svc.playback()).take(30)) {
        // Match to the same kind Trakt reported so a title shared by a movie
        // and a show can't paint the wrong poster's progress bar.
        final hit = idx.match(p.item.title,
            kind: p.isShow ? StreamKind.series : StreamKind.movie);
        if (hit?.id != null) {
          extras['${hit!.id}'] = p.progress.clamp(0.0, 1.0);
        }
      }
      // Canonical (key-sorted) encoding so the compare is insertion-order
      // independent — a self-invalidate must fire only on a real change.
      final enc = jsonEncode({
        for (final k in extras.keys.toList()..sort()) k: extras[k],
      });
      if (enc != raw) {
        await repo.setSetting(extrasKey, enc);
        ref.invalidateSelf();
      }
    } catch (_) {/* offline — local progress still shows */}
  }());
  return map;
});

final recentlyWatchedProvider = FutureProvider<List<StreamItem>>((ref) async {
  final repo = await ref.watch(repositoryProvider.future);
  final pl = ref.watch(activePlaylistProvider);
  if (pl?.id == null) return [];
  return repo.recentlyWatched(pl!.id!);
});

/// Local progress fraction for a movie that has NO library stream row
/// (debrid-only titles) — keyed by clean title via [movieProgressKey]. Backs
/// the Resume button on detail pages for titles the id-keyed
/// [progressFractionsProvider] can't cover.
final titleProgressProvider = FutureProvider.autoDispose
    .family<({double fraction, bool watched})?, String>((ref, cleanedTitle) async {
  final repo = await ref.watch(repositoryProvider.future);
  final all = await repo.db.episodeProgressAll();
  final p = all[movieProgressKey(cleanedTitle)];
  if (p == null) return null;
  return (fraction: p.fraction, watched: p.watched);
});

/// Every started episode's local progress, keyed by ep_key — backs the
/// watched/season marks in the player's Episodes panel. autoDispose: the
/// underlying table is tiny and re-read on each panel open, so marks are
/// always current.
final episodeProgressProvider = FutureProvider.autoDispose<
    Map<String, ({double fraction, bool watched, int updatedAt})>>((ref) async {
  final repo = await ref.watch(repositoryProvider.future);
  return repo.db.episodeProgressAll();
});

/// (season, episode) pairs watched on Trakt for a show title — so the series
/// page can mark episodes seen even when they were watched on another device.
/// Empty when Trakt is off; cached by the service so it's cheap to watch.
final traktWatchedEpisodesProvider =
    FutureProvider.family<Set<(int, int)>, String>((ref, title) async {
  try {
    if (!await ref.watch(traktConnectedProvider.future)) return {};
    final svc = await ref.watch(traktServiceProvider.future);
    // await: without it the future escapes the try and a Trakt failure
    // errors the provider instead of degrading to "no marks", which is
    // what the doc above promises (and what the series screen expects).
    return await svc.watchedEpisodesFor(title);
  } catch (_) {
    return {};
  }
});

final favoritesListProvider = FutureProvider<List<StreamItem>>((ref) async {
  final repo = await ref.watch(repositoryProvider.future);
  ref.watch(favoriteIdsProvider); // refresh when favorites change
  ref.watch(favoriteKeysProvider);
  final library = await repo.favorites();
  // Favorited titles with NO library row (debrid-only) still deserve a card —
  // synthesize one from the key, exactly like Continue Watching does. The
  // library rows already cover every key the projection matched.
  final covered = <String>{
    for (final it in library) cwKeyForTitle(it.name, it.kind)
  };
  final keyRows = await repo.db.db.query('favorites_v2',
      where: "deleted=0 AND kind IN ('movie','series')",
      orderBy: 'added_at DESC');
  final pl = ref.watch(activePlaylistProvider);
  final plId = pl?.id ?? 0;
  String titleCase(String v) => v
      .split(' ')
      .map((w) => w.isEmpty ? w : '${w[0].toUpperCase()}${w.substring(1)}')
      .join(' ');
  final extras = <StreamItem>[
    for (final r in keyRows)
      if (!covered.contains(r['fav_key'] as String) &&
          ((r['fav_key'] as String).startsWith('movie:') ||
              (r['fav_key'] as String).startsWith('show:')))
        StreamItem(
          playlistId: plId,
          kind: (r['fav_key'] as String).startsWith('show:')
              ? StreamKind.series
              : StreamKind.movie,
          name: titleCase((r['fav_key'] as String)
              .substring((r['fav_key'] as String).indexOf(':') + 1)),
          url: '',
        ),
  ];
  return [...library, ...extras];
});

/// Event-style live channels for the Sports tab.
final sportsEventsProvider = FutureProvider<List<StreamItem>>((ref) async {
  final repo = await ref.watch(repositoryProvider.future);
  final pl = ref.watch(activePlaylistProvider);
  if (pl?.id == null) return [];
  return repo.sportsEvents(pl!.id!);
});

/// First N items of a kind (for "Movies for You" / "TV Shows" home rows).
/// Snapshot-backed: the underlying query sorts an entire (playlist, kind)
/// partition just to emit 20 rows — fine in the background, not on the paint
/// path of every single launch.
final kindSampleProvider =
    FutureProvider.family<List<StreamItem>, StreamKind>((ref, kind) async {
  final repo = await ref.watch(repositoryProvider.future);
  final pl = ref.watch(activePlaylistProvider);
  if (pl?.id == null) return [];
  final plId = pl!.id!;
  return snapshotStreamRow(
      ref,
      'home:snap:$plId:kind:${kind.name}',
      () => repo.page(
          playlistId: plId, kind: kind, groupTitle: null, offset: 0, limit: 20));
});

/// Catalogue of home rows the user can toggle/reorder.
class HomeRow {
  final String id;
  final String label;
  const HomeRow(this.id, this.label);
}

// Note: the Trakt watchlist + custom lists render always-on when connected
// (see home_feed_screen), so they're intentionally not toggleable rows here.
const kAllHomeRows = <HomeRow>[
  HomeRow('continue', 'Continue Watching'),
  HomeRow('favorites', 'My Favorites'),
  HomeRow('recent', 'Recently Watched'),
  HomeRow('movies', 'Movies for You'),
  HomeRow('series', 'TV Shows'),
];

const _defaultHomeRows = 'continue,favorites,recent,movies,series';

/// Ordered list of enabled home-row ids, persisted in settings.
final homeConfigProvider = FutureProvider<List<String>>((ref) async {
  final repo = await ref.watch(repositoryProvider.future);
  final raw = await repo.getSetting('home_rows') ?? _defaultHomeRows;
  return raw.split(',').where((s) => s.isNotEmpty).toList();
});

Future<void> saveHomeConfig(WidgetRef ref, List<String> ids) async {
  final repo = await ref.read(repositoryProvider.future);
  await repo.setSetting('home_rows', ids.join(','));
  ref.invalidate(homeConfigProvider);
}

/// Favorite stream ids for the active source. Backed by a notifier so a toggle
/// can flip the set *optimistically* — every watcher (buttons, hearts, rails)
/// updates the same frame, before the DB write round-trips.
final favoriteIdsProvider =
    AsyncNotifierProvider<FavoriteIdsNotifier, Set<int>>(
        FavoriteIdsNotifier.new);

class FavoriteIdsNotifier extends AsyncNotifier<Set<int>> {
  @override
  Future<Set<int>> build() async {
    final repo = await ref.watch(repositoryProvider.future);
    return repo.favoriteIds();
  }

  /// Flip an item in-place so the UI reacts instantly, then persist by the
  /// portable key. Reverts the optimistic change if the write fails. Items
  /// without a library row (debrid-only) skip the id-set flip — their star
  /// state comes from [favoriteKeysProvider].
  Future<void> toggle(StreamItem item, bool fav) async {
    final previous = state.valueOrNull ?? const <int>{};
    final id = item.id;
    if (id != null) {
      final next = Set<int>.of(previous);
      fav ? next.add(id) : next.remove(id);
      state = AsyncData(next);
    }
    try {
      final repo = await ref.read(repositoryProvider.future);
      await repo.toggleFavorite(item, fav);
      // The projection may have starred sibling variants — re-read.
      ref.invalidateSelf();
      ref.invalidate(favoriteKeysProvider);
    } catch (_) {
      if (id != null) state = AsyncData(previous);
      rethrow;
    }
  }
}

/// Favorited portable keys (movie:/show:/live:*) — the star state for items
/// with no library row, where the id set can't represent them.
final favoriteKeysProvider = FutureProvider<Set<String>>((ref) async {
  final repo = await ref.watch(repositoryProvider.future);
  return repo.favoriteKeys();
});

/// Favorites of one kind for the active source — backs the categorized
/// "My List" rows on Home. Re-runs whenever favorites change.
final favoritesByKindProvider =
    FutureProvider.family<List<StreamItem>, StreamKind>((ref, kind) async {
  ref.watch(favoriteIdsProvider);
  final repo = await ref.watch(repositoryProvider.future);
  final pl = ref.watch(activePlaylistProvider);
  if (pl?.id == null) return [];
  final items = await repo.favoritesByKind(pl!.id!, kind);
  if (kind == StreamKind.live) return items;
  final off = (await ref.watch(archiveProvider.future)).offMyList;
  if (off.isEmpty) return items;
  return [
    for (final it in items)
      if (!off.contains(favKeyForItem(it))) it,
  ];
});

/// Refresh every provider that depends on the Trakt account. Must be called
/// after connect / disconnect / a health-check retry: home data is
/// session-cached now, so any provider missed here simply never updates.
/// Scrub-preview thumbnails spin up a SECOND video decoder plus a second
/// connection to the stream to sample frames — smooth on a phone, but on a
/// low-power TV box it contends with the foreground decoder and stutters
/// playback. OFF by default; opt in from Settings → Playback. Bump
/// [seekPreviewsRevProvider] after toggling to re-read.
final seekPreviewsRevProvider = StateProvider<int>((ref) => 0);
final seekPreviewsProvider = FutureProvider<bool>((ref) async {
  ref.watch(seekPreviewsRevProvider);
  final repo = await ref.watch(repositoryProvider.future);
  return (await repo.getSetting('seek_previews')) == '1';
});

void refreshTraktData(WidgetRef ref) {
  ref.invalidate(traktConnectedProvider);
  ref.invalidate(traktUsernameProvider);
  ref.invalidate(traktNeedsReconnectProvider);
  ref.invalidate(traktWatchlistProvider);
  ref.invalidate(traktListsProvider);
  ref.invalidate(featuredProvider);
  ref.invalidate(continueWatchingProvider);
  ref.invalidate(watchedIdsProvider);
}

/// Single entry point for favoriting: toggles locally, refreshes the favorite
/// providers, and (for movies/shows) mirrors the change onto the Trakt
/// watchlist so "My List" and Trakt stay the same list.
Future<void> setFavorite(WidgetRef ref, StreamItem item, bool fav) async {
  // Optimistic + persisted: flips favoriteIds this frame so buttons/hearts react
  // instantly; the write is awaited inside toggle(). Then re-query the DB-backed
  // favorite rails now that the row exists, so they reflect the change too.
  // Debrid-only titles (id == null) are favoritable too since v5 — their state
  // rides favorites_v2 by portable key.
  await ref.read(favoriteIdsProvider.notifier).toggle(item, fav);
  ref.invalidate(favoritesListProvider);
  ref.invalidate(favoritesByKindProvider(item.kind));
  if (item.kind == StreamKind.movie || item.kind == StreamKind.series) {
    // Fire-and-forget: Trakt sync must never block or fail the local toggle.
    ref
        .read(traktServiceProvider)
        .valueOrNull
        ?.setInWatchlist(item.name,
            isShow: item.kind == StreamKind.series, inList: fav)
        .then((_) {
      try {
        ref.invalidate(traktWatchlistProvider);
      } catch (_) {/* screen gone */}
    });
  }
}

/// Search results (debounced query set by the search screen).
final searchQueryProvider = StateProvider.autoDispose<String>((ref) => '');

final searchResultsProvider =
    FutureProvider.autoDispose<List<StreamItem>>((ref) async {
  final repo = await ref.watch(repositoryProvider.future);
  final pl = ref.watch(activePlaylistProvider);
  final q = ref.watch(searchQueryProvider).trim();
  if (pl?.id == null || q.length < 2) return [];
  return repo.search(playlistId: pl!.id!, query: q);
});

// ---------------------------------------------------------------------------
// Paged channel loader — infinite scroll over a single category. Holds only a
// sliding window of rows in memory, never the full 40k set.
// ---------------------------------------------------------------------------

class ChannelPageState {
  final List<StreamItem> items;
  final bool loading;
  final bool reachedEnd;
  const ChannelPageState({
    this.items = const [],
    this.loading = false,
    this.reachedEnd = false,
  });

  ChannelPageState copyWith({
    List<StreamItem>? items,
    bool? loading,
    bool? reachedEnd,
  }) =>
      ChannelPageState(
        items: items ?? this.items,
        loading: loading ?? this.loading,
        reachedEnd: reachedEnd ?? this.reachedEnd,
      );
}

class ChannelPager extends StateNotifier<ChannelPageState> {
  ChannelPager(this._repo, this._playlistId, this._kind, this._group)
      : super(const ChannelPageState()) {
    loadMore();
  }

  /// Inert pager used while the repository is still initialising.
  ChannelPager.empty()
      : _repo = null,
        _playlistId = 0,
        _kind = StreamKind.live,
        _group = null,
        super(const ChannelPageState(reachedEnd: true));

  final LibraryRepository? _repo;
  final int _playlistId;
  final StreamKind _kind;
  final String? _group;
  static const _pageSize = 60;
  bool _busy = false;

  Future<void> loadMore() async {
    final repo = _repo;
    if (repo == null || _busy || state.reachedEnd) return;
    _busy = true;
    state = state.copyWith(loading: true);
    final page = await repo.page(
      playlistId: _playlistId,
      kind: _kind,
      groupTitle: _group,
      offset: state.items.length,
      limit: _pageSize,
    );
    state = state.copyWith(
      items: [...state.items, ...page],
      loading: false,
      reachedEnd: page.length < _pageSize,
    );
    _busy = false;
  }
}

/// Family keyed by the (playlist, kind, group) tuple so switching categories
/// spins up an isolated pager and disposes the old one.
final channelPagerProvider = StateNotifierProvider.autoDispose
    .family<ChannelPager, ChannelPageState, ChannelPageKey>((ref, key) {
  final repo = ref.watch(repositoryProvider).valueOrNull;
  if (repo == null) {
    return ChannelPager.empty();
  }
  return ChannelPager(repo, key.playlistId, key.kind, key.group);
});

@immutable
class ChannelPageKey {
  final int playlistId;
  final StreamKind kind;
  final String? group;
  const ChannelPageKey(this.playlistId, this.kind, this.group);

  @override
  bool operator ==(Object other) =>
      other is ChannelPageKey &&
      other.playlistId == playlistId &&
      other.kind == kind &&
      other.group == group;

  @override
  int get hashCode => Object.hash(playlistId, kind, group);
}
