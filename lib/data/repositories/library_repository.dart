import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart' hide Category;

import '../db/app_database.dart';
import '../db/sync_origin.dart';
import '../models/models.dart';
import '../sources/m3u_parser.dart';
import '../sources/xtream_client.dart';

class SyncProgress {
  final String stage;
  final int written;
  const SyncProgress(this.stage, [this.written = 0]);
}

/// Orchestrates fetch → parse (isolate) → bulk persist for a source.
class LibraryRepository {
  LibraryRepository(this.db);
  final AppDatabase db;

  Future<List<Playlist>> playlists() => db.playlists();

  Future<Playlist> addPlaylist(Playlist pl,
      {SyncOrigin origin = SyncOrigin.local}) async {
    final id = await db.insertPlaylist(pl, origin: origin);
    return pl.copyWith(id: id);
  }

  Future<void> removePlaylist(int id,
          {SyncOrigin origin = SyncOrigin.local}) =>
      db.deletePlaylist(id, origin: origin);

  /// Recreate the debrid-only placeholder source when the setup calls for one
  /// but no source exists. Returns true when it added one.
  ///
  /// The placeholder ([kDebridSentinelUrl]) is deliberately **never synced** —
  /// it carries no information, it only gives the rest of the app a source id
  /// to key on. The consequence, unnoticed until someone actually did it: a
  /// debrid-only user signing in on a NEW device pulled their Real-Debrid
  /// token and every scrap of watch state, and still had zero playlists. The
  /// boot router requires a playlist, so they sat on the welcome screen
  /// forever, signed in, with nothing to press.
  ///
  /// The fix is to *derive* the placeholder rather than transport it: if the
  /// account brought debrid credentials and there is no source, this setup is
  /// by definition debrid-only, so recreate the marker locally. Idempotent and
  /// safe to call on every pull.
  Future<bool> ensureDebridPlaceholder() async {
    if ((await playlists()).isNotEmpty) return false;
    // The token is the real signal that this is a debrid setup; `rd_enabled`
    // only gets a vote when it is an explicit opt-out. Reading it the other
    // way round would leave someone stranded on the welcome screen because a
    // flag they never touched had never been written.
    final token = await getSetting('rd_token');
    if (token == null || token.isEmpty) return false;
    if (await getSetting('rd_enabled') == '0') return false;
    await addPlaylist(
      origin: SyncOrigin.system,
      Playlist(
        name: 'Real-Debrid',
        kind: SourceKind.m3u,
        url: kDebridSentinelUrl,
        createdAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    return true;
  }

  /// Full sync. Emits coarse progress so the UI can show a live status.
  Stream<SyncProgress> sync(Playlist pl) async* {
    if (pl.id == null) throw ArgumentError('playlist must be persisted first');
    if (isDebridSentinel(pl)) {
      // Debrid-only placeholder source — carries no streams, nothing to fetch.
      yield const SyncProgress('Done', 0);
      return;
    }

    List<StreamItem> items;
    if (pl.kind == SourceKind.m3u) {
      yield const SyncProgress('Downloading playlist…');
      final dio = Dio(BaseOptions(
        connectTimeout: const Duration(seconds: 20),
        receiveTimeout: const Duration(seconds: 120),
        headers: {'User-Agent': 'Lumen/1.0'},
      ));
      dio.httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () =>
            HttpClient()
              // IPTV portals routinely run self-signed/expired certs, but the
              // bypass is scoped to the USER'S OWN portal host — not every host
              // this client might ever be pointed at.
              ..badCertificateCallback = (cert, host, port) =>
                  host == Uri.tryParse(pl.url)?.host,
      );
      final res = await dio.get(pl.url,
          options: Options(responseType: ResponseType.plain));
      yield const SyncProgress('Parsing channels…');
      // Parse off the UI thread — a 40k-line M3U is multi-MB.
      items = await compute(parseM3u, M3uParseArgs(pl.id!, res.data as String));
    } else {
      final client = XtreamClient(pl);
      yield const SyncProgress('Connecting to portal…');
      // Surfaces a clear "check username/password/URL" error if login fails.
      await client.authenticate();
      // Bridge the client's per-phase callbacks into yielded progress so the
      // UI shows "Loading movies…", "Indexing…", etc. instead of sitting on a
      // frozen "Starting…" for the whole (often multi-minute) fetch — the main
      // reason Xtream syncs looked hung while M3U (which already yielded) didn't.
      final progress = StreamController<SyncProgress>();
      late List<StreamItem> fetched;
      final job = client
          .fetchAll(onStage: (s) => progress.add(SyncProgress(s)))
          .then((v) => fetched = v)
          .whenComplete(progress.close);
      yield* progress.stream;
      await job; // rethrows a clear error if a phase failed/timed out
      items = fetched;
    }

    yield SyncProgress('Saving ${items.length} items…');
    var lastReported = 0;
    final count = await db.replaceStreams(
      pl.id!,
      items,
      onProgress: (w) {
        // throttle: report every ~2000 rows
        if (w - lastReported >= 2000) lastReported = w;
      },
    );
    await db.markSynced(pl.id!, count);
    _episodeCache.clear(); // series ids may have changed with the new index
    yield SyncProgress('Done', count);
  }

  Future<List<Category>> categories(int playlistId, StreamKind kind) =>
      db.categories(playlistId, kind);

  Future<List<StreamItem>> page({
    required int playlistId,
    required StreamKind kind,
    String? groupTitle,
    required int offset,
    required int limit,
  }) =>
      db.streamsInCategory(
        playlistId: playlistId,
        kind: kind,
        groupTitle: groupTitle,
        offset: offset,
        limit: limit,
      );

  Future<List<StreamItem>> search({
    required int playlistId,
    StreamKind? kind,
    required String query,
    int limit = 200,
  }) =>
      db.search(
          playlistId: playlistId, kind: kind, query: query, limit: limit);

  Future<List<StreamItem>> searchInCategory({
    required int playlistId,
    required StreamKind kind,
    required String groupTitle,
    required String query,
  }) =>
      db.searchInCategory(
          playlistId: playlistId,
          kind: kind,
          groupTitle: groupTitle,
          query: query);

  Future<Set<int>> favoriteIds() => db.favoriteIds();
  Future<Set<String>> favoriteKeys() => db.favoriteKeys();
  Future<void> toggleFavorite(StreamItem item, bool fav) =>
      db.toggleFavorite(item, fav);
  Future<List<StreamItem>> favorites() => db.favorites();
  Future<List<StreamItem>> favoritesByKind(int playlistId, StreamKind kind) =>
      db.favoritesByKind(playlistId, kind);
  Future<void> markWatched(String key) => db.markWatched(key);
  Future<void> markWatchedMany(Iterable<String> keys,
          {SyncOrigin origin = SyncOrigin.local}) =>
      db.markWatchedMany(keys, origin: origin);
  Future<void> unmarkWatched(String key) => db.unmarkWatched(key);
  Future<Set<int>> watchedIds(int playlistId) => db.watchedIds(playlistId);
  Future<Map<int, double>> progressFractions() => db.progressFractions();

  /// All movies + series of one playlist (one query) — the TitleIndex source.
  Stream<StreamItem> vodItemsStream(int playlistId) =>
      db.vodItemsStream(playlistId);

  /// Providers often carry the same movie/show in several languages, prefixed
  /// like "EN | Title", "EN - Title", "ENGLISH: Title". When we pick a title
  /// match to play (Trakt / TMDB / discovery), prefer the English-labelled one
  /// and only fall back to another language if there's no English entry.
  static final _enLabel =
      RegExp(r'^\s*(en|eng|english)\b', caseSensitive: false);

  static StreamItem? preferEnglish(List<StreamItem> hits) {
    if (hits.isEmpty) return null;
    for (final h in hits) {
      if (_enLabel.hasMatch(h.name)) return h;
    }
    return hits.first;
  }

  Future<List<StreamItem>> sportsEvents(int playlistId) =>
      db.sportsEvents(playlistId);

  // Home feed.
  Future<List<StreamItem>> continueWatching(int playlistId) =>
      db.continueWatching(playlistId);
  Future<List<StreamItem>> recentlyWatched(int playlistId) =>
      db.recentlyWatched(playlistId);
  Future<List<StreamItem>> featured(int playlistId) => db.featured(playlistId);
  Future<List<StreamItem>> categoryPreview(
          int playlistId, StreamKind kind, String group) =>
      db.categoryPreview(playlistId: playlistId, kind: kind, groupTitle: group);

  // Pinned categories (keyed by the portable source key since v5).
  Future<List<String>> pinnedCategories(Playlist playlist, StreamKind kind) =>
      db.pinnedCategories(playlist, kind);
  Future<void> setPinned(
          Playlist playlist, StreamKind kind, String name, bool p) =>
      db.setPinned(playlist, kind, name, p);

  // Settings.

  /// Notified after every settings write. The credential vault installs itself
  /// here (see `installVaultAutoSave`) so its backup stays fresh no matter
  /// which screen or service changed an account — previously the backup was
  /// only refreshed on app start and after adding a source, so keys entered
  /// in a session that ended without a relaunch were simply never backed up.
  static void Function(LibraryRepository repo, String key)? onSettingChanged;

  Future<String?> getSetting(String key) => db.getSetting(key);
  Future<void> setSetting(String key, String? value,
      {SyncOrigin origin = SyncOrigin.local}) async {
    await db.setSetting(key, value, origin: origin);
    onSettingChanged?.call(this, key);
  }

  /// Session cache for [seriesEpisodes]: get_series_info is a portal
  /// round-trip and the series screen now merges up to four entries per open,
  /// so reopening a show must not refire identical calls. 30-minute TTL keeps
  /// airing shows honest; cleared wholesale after a re-sync.
  final _episodeCache = <String, (int, List<Episode>)>{};
  static const _episodeCacheTtlMs = 30 * 60 * 1000;

  /// Resolve series episodes on demand (Xtream only).
  Future<List<Episode>> seriesEpisodes(Playlist pl, String seriesId) async {
    if (pl.kind != SourceKind.xtream) return [];
    final now = DateTime.now().millisecondsSinceEpoch;
    final hit = _episodeCache[seriesId];
    if (hit != null && now - hit.$1 < _episodeCacheTtlMs) return hit.$2;
    final eps = await XtreamClient(pl).seriesEpisodes(seriesId);
    if (eps.isNotEmpty) _episodeCache[seriesId] = (now, eps);
    return eps;
  }
}
