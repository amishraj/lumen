import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/models/models.dart';
import '../data/repositories/library_repository.dart';
import '../data/sources/realdebrid_service.dart';
import '../platform/app_storage.dart';
import '../platform/native_downloads.dart';
import '../shared/title_keys.dart';
import '../shared/title_utils.dart';
import 'providers.dart';

/// Offline downloads (macOS / iOS / Windows): fetch a resolved stream to local storage
/// so it plays with no network at all — the flight case.
///
/// Split deliberately in two layers:
///  - [DownloadManager] only moves bytes. It is handed a concrete URL and an
///    identity; it downloads sequentially, survives pause/resume via HTTP
///    Range, persists progress to the `downloads` table, and never touches
///    the network to *decide* anything.
///  - The resolve helpers below ([startMovieDownload] and friends) live in
///    the widget layer, where a WidgetRef exists, and do the debrid scrape /
///    quality pick / IPTV fallback before handing the manager a URL.
///
/// One transfer at a time: parallel downloads on a phone share the same pipe
/// and all arrive later; a visible queue that drains in order is both faster
/// to first-completed-file and easier to reason about. [orderQueue] decides who
/// is next.
///
/// On iOS the bytes are moved by the system rather than by this process, so a
/// download survives leaving the app; see [NativeDownloads]. The queue, its
/// order and the database rows are the same on every platform.

/// Where downloads exist as a product surface. The ask is desktop-and-pocket
/// offline viewing; TV boxes have neither the storage habits nor the UI for
/// managing gigabytes of files.
bool get downloadsSupported =>
    Platform.isMacOS || Platform.isIOS || Platform.isWindows;

/// Where a task is in its life. Stored as the string name in the DB.
enum DownloadStatus { queued, active, paused, done, error }

/// Resolves the on-disk home of downloads, and — the point of the class —
/// resolves it *freshly every launch*.
///
/// iOS hands an app a data container named by a UUID that the OS reassigns on
/// every update and reinstall. An absolute path captured at download time
/// (which is what v2.1 stored) is therefore dead the next time the user
/// updates the app: the file is still there, under a different container, but
/// nothing can find it. Downloads store a bare **file name**; the directory is
/// asked for at runtime and joined on.
class DownloadPaths {
  DownloadPaths._();

  static Directory? _dir;
  static Directory? _art;

  /// Set once at manager start-up, so the sync [absolute] below can work from
  /// widget code without an await on every row.
  static Future<void> prime() async {
    final base = await appDataDirectory();
    final dir = Directory('${base.path}/downloads');
    if (!await dir.exists()) await dir.create(recursive: true);
    final art = Directory('${dir.path}/art');
    if (!await art.exists()) await art.create(recursive: true);
    _dir = dir;
    _art = art;
  }

  static Future<Directory> dir() async {
    if (_dir == null) await prime();
    return _dir!;
  }

  static Future<Directory> artDir() async {
    if (_art == null) await prime();
    return _art!;
  }

  /// Absolute path for a stored media file name — null until [prime] has run.
  static String? absolute(String? file) =>
      (_dir == null || file == null || file.isEmpty)
          ? null
          : '${_dir!.path}/$file';

  /// Absolute path for a stored poster file name.
  static String? art(String? file) =>
      (_art == null || file == null || file.isEmpty)
          ? null
          : '${_art!.path}/$file';

  /// A filesystem-safe name that stays stable per key (so resume finds its
  /// half-file) and keeps the source extension (so the player's demuxer gets
  /// its usual hint).
  static String fileNameFor(String key, String url) {
    final safe = key.replaceAll(RegExp(r'[^a-z0-9]+'), '_');
    var ext = '.mp4';
    final path = Uri.tryParse(url)?.path ?? '';
    final dot = path.lastIndexOf('.');
    if (dot > 0 && path.length - dot <= 5) ext = path.substring(dot);
    return '$safe$ext';
  }

  static String posterNameFor(String key) =>
      '${key.replaceAll(RegExp(r'[^a-z0-9]+'), '_')}.jpg';
}

class DownloadTask {
  const DownloadTask({
    required this.key,
    required this.title,
    this.showTitle,
    required this.isEpisode,
    this.season,
    this.episode,
    required this.url,
    required this.file,
    required this.status,
    this.error,
    this.quality,
    this.receivedBytes = 0,
    this.totalBytes,
    this.createdAt = 0,
    this.showKey,
    this.episodeTitle,
    this.year,
    this.poster,
    this.posterUrl,
    this.overview,
    this.runtimeSecs,
  });

  final String key; // movie:<tk> or <tk>|s{n}e{n} — the progress key space
  final String title; // display: movie title, or "S1E4 · Episode name"
  final String? showTitle; // episodes only
  final bool isEpisode;
  final int? season;
  final int? episode;
  final String url;

  /// Name relative to the downloads directory — never an absolute path.
  /// See [DownloadPaths].
  final String file;
  final DownloadStatus status;
  final String? error;
  final String? quality;
  final int receivedBytes;
  final int? totalBytes;
  final int createdAt;

  // ---- Offline metadata (v7) ----------------------------------------------
  /// titleKey of the parent show — the grouping key for the offline library.
  final String? showKey;
  final String? episodeTitle;
  final String? year;

  /// Locally-saved poster file name (under `<downloads>/art`). This is what
  /// the offline screen renders; [posterUrl] is only a re-fetch hint.
  final String? poster;
  final String? posterUrl;
  final String? overview;
  final int? runtimeSecs;

  /// Absolute media path, resolved against the *current* container.
  String? get path => DownloadPaths.absolute(file);

  /// Absolute poster path, resolved against the current container.
  String? get posterPath => DownloadPaths.art(poster);

  double? get fraction => (totalBytes == null || totalBytes! <= 0)
      ? null
      : (receivedBytes / totalBytes!).clamp(0.0, 1.0);

  bool get isReady => status == DownloadStatus.done;

  /// True while bytes are moving or waiting to move — the "in progress"
  /// section of the offline library.
  bool get isPending =>
      status == DownloadStatus.active ||
      status == DownloadStatus.queued ||
      status == DownloadStatus.paused ||
      status == DownloadStatus.error;

  /// The show an episode belongs to, keyed for grouping. Falls back to the
  /// display title for rows written before v7 stored a show key.
  String get groupKey =>
      isEpisode ? (showKey ?? titleKey(showTitle ?? title)) : key;

  DownloadTask copyWith({
    DownloadStatus? status,
    String? error,
    String? url,
    int? receivedBytes,
    int? totalBytes,
    String? poster,
  }) =>
      DownloadTask(
        key: key,
        title: title,
        showTitle: showTitle,
        isEpisode: isEpisode,
        season: season,
        episode: episode,
        url: url ?? this.url,
        file: file,
        status: status ?? this.status,
        error: error,
        quality: quality,
        receivedBytes: receivedBytes ?? this.receivedBytes,
        totalBytes: totalBytes ?? this.totalBytes,
        createdAt: createdAt,
        showKey: showKey,
        episodeTitle: episodeTitle,
        year: year,
        poster: poster ?? this.poster,
        posterUrl: posterUrl,
        overview: overview,
        runtimeSecs: runtimeSecs,
      );

  static DownloadTask fromRow(Map<String, Object?> r) {
    // v7 moved to a relative name; pre-v7 rows are backfilled by the
    // migration, but a row written by an even older binary (schema
    // downgrade is a supported no-op) can still hold an absolute path.
    final rawFile = (r['file'] as String?) ?? '';
    final legacy = '${r['path'] ?? ''}';
    final file = rawFile.isNotEmpty
        ? rawFile
        : (legacy.isEmpty ? '' : legacy.split('/').last);
    return DownloadTask(
      key: r['key'] as String,
      title: r['title'] as String,
      showTitle: r['show_title'] as String?,
      isEpisode: '${r['kind']}' == 'episode',
      season: r['season'] as int?,
      episode: r['episode'] as int?,
      url: r['url'] as String,
      file: file,
      status: DownloadStatus.values.firstWhere(
          (s) => s.name == '${r['status']}',
          orElse: () => DownloadStatus.error),
      error: r['error'] as String?,
      quality: r['quality'] as String?,
      receivedBytes: (r['received_bytes'] as int?) ?? 0,
      totalBytes: r['total_bytes'] as int?,
      createdAt: (r['created_at'] as int?) ?? 0,
      showKey: r['show_key'] as String?,
      episodeTitle: r['episode_title'] as String?,
      year: r['year'] as String?,
      poster: r['poster'] as String?,
      posterUrl: r['poster_url'] as String?,
      overview: r['overview'] as String?,
      runtimeSecs: r['runtime_secs'] as int?,
    );
  }
}

/// Season then episode, with specials (season 0) after the numbered seasons.
int compareEpisodes(DownloadTask a, DownloadTask b) =>
    _compareEpisodeNumbers(a.season, a.episode, b.season, b.episode);

int _compareEpisodeNumbers(int? sa, int? ea, int? sb, int? eb) {
  int rank(int? s) => (s == null || s == 0) ? 1 << 30 : s;
  final s = rank(sa).compareTo(rank(sb));
  return s != 0 ? s : (ea ?? 0).compareTo(eb ?? 0);
}

/// The order waiting downloads run in.
///
/// Places in the queue are first come, first served. Within the places a show
/// holds, its episodes run in story order whatever order they were tapped in.
/// So a film keeps its turn, and episode 1 never waits behind episode 5.
List<DownloadTask> orderQueue(Iterable<DownloadTask> tasks) {
  // Rows arrive newest first; reversing before a stable sort keeps two rows
  // created in the same millisecond in the order they were added.
  final arrival = _stableSort(tasks.toList().reversed.toList(),
      (a, b) => a.createdAt.compareTo(b.createdAt));
  final shows = <String, List<DownloadTask>>{};
  for (final t in arrival) {
    if (t.isEpisode) shows.putIfAbsent(t.groupKey, () => []).add(t);
  }
  final next = {
    for (final e in shows.entries)
      e.key: _stableSort(e.value, compareEpisodes).iterator
  };
  return [
    for (final t in arrival)
      if (t.isEpisode) (next[t.groupKey]!..moveNext()).current else t
  ];
}

List<DownloadTask> _stableSort(
    List<DownloadTask> l, int Function(DownloadTask, DownloadTask) by) {
  final indexed = l.indexed.toList()
    ..sort((a, b) {
      final c = by(a.$2, b.$2);
      return c != 0 ? c : a.$1.compareTo(b.$1);
    });
  return [for (final (_, t) in indexed) t];
}

/// One show's downloaded episodes, already sorted — the unit the offline
/// library browses by.
class DownloadedShow {
  const DownloadedShow({
    required this.key,
    required this.title,
    required this.episodes,
  });

  final String key;
  final String title;

  /// Season-then-episode order, so the list reads like the show does.
  final List<DownloadTask> episodes;

  int get bytes => episodes.fold(0, (s, t) => s + t.receivedBytes);
  int get readyCount => episodes.where((e) => e.isReady).length;

  /// The first poster any episode managed to save.
  String? get poster {
    for (final e in episodes) {
      if (e.poster != null) return e.poster;
    }
    return null;
  }

  String? get posterUrl {
    for (final e in episodes) {
      if (e.posterUrl != null) return e.posterUrl;
    }
    return null;
  }

  /// "S1 E1–E8" style span, or the single episode when there is only one.
  String get seasonSummary {
    final seasons = <int>{for (final e in episodes) e.season ?? 0}.toList()
      ..sort();
    if (seasons.length == 1) {
      return 'Season ${seasons.first} · ${episodes.length} '
          '${episodes.length == 1 ? 'episode' : 'episodes'}';
    }
    return '${seasons.length} seasons · ${episodes.length} episodes';
  }
}

/// The whole offline library, split the way it is browsed. Built purely from
/// local rows, so it renders identically with the radio off.
class DownloadLibrary {
  const DownloadLibrary({
    required this.movies,
    required this.shows,
    required this.pending,
    required this.all,
  });

  /// Finished films, newest download first.
  final List<DownloadTask> movies;

  /// Shows with at least one finished episode, newest download first.
  final List<DownloadedShow> shows;

  /// Anything not finished: what is downloading, then what is waiting in the
  /// order it will run, then what needs the user (paused or failed).
  final List<DownloadTask> pending;

  final List<DownloadTask> all;

  bool get isEmpty => all.isEmpty;
  bool get hasReady => movies.isNotEmpty || shows.isNotEmpty;
  int get readyCount =>
      movies.length + shows.fold<int>(0, (s, x) => s + x.readyCount);
  int get usedBytes => all.fold(0, (s, t) => s + t.receivedBytes);

  static DownloadLibrary from(List<DownloadTask> tasks) {
    final movies = <DownloadTask>[];
    final pending = <DownloadTask>[];
    final byShow = <String, List<DownloadTask>>{};

    for (final t in tasks) {
      if (!t.isReady) {
        pending.add(t);
        continue;
      }
      if (t.isEpisode) {
        byShow.putIfAbsent(t.groupKey, () => []).add(t);
      } else {
        movies.add(t);
      }
    }

    final shows = <DownloadedShow>[];
    byShow.forEach((k, eps) {
      eps.sort((a, b) {
        final s = (a.season ?? 0).compareTo(b.season ?? 0);
        return s != 0 ? s : (a.episode ?? 0).compareTo(b.episode ?? 0);
      });
      shows.add(DownloadedShow(
        key: k,
        title: eps.first.showTitle ?? eps.first.title,
        episodes: eps,
      ));
    });
    // Newest download first, matching the flat list people are used to.
    int newest(List<DownloadTask> l) =>
        l.fold(0, (m, t) => t.createdAt > m ? t.createdAt : m);
    shows.sort((a, b) => newest(b.episodes).compareTo(newest(a.episodes)));
    movies.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    List<DownloadTask> queued(bool Function(DownloadTask) where) =>
        orderQueue(pending.where(where));

    return DownloadLibrary(
        movies: movies,
        shows: shows,
        pending: [
          ...queued((t) => t.status == DownloadStatus.active),
          ...queued((t) => t.status == DownloadStatus.queued),
          ...queued((t) =>
              t.status == DownloadStatus.paused ||
              t.status == DownloadStatus.error),
        ],
        all: tasks);
  }
}

/// Human-readable byte count for storage feedback ("1.4 GB").
String formatBytes(int bytes) {
  if (bytes < 1024 * 1024) return '${(bytes / 1024).round()} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).round()} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
}

class DownloadManager extends StateNotifier<List<DownloadTask>> {
  DownloadManager(this._repoFuture, {NativeDownloads? native})
      : _native = native,
        super(const []) {
    _ready = _load();
    if (native != null) {
      _nativeEvents = native.events.listen(_onNativeEvent);
      _lifecycle = AppLifecycleListener(onStateChange: _onLifecycle);
    }
  }

  /// Set on iOS, where the system moves the bytes. Null everywhere else.
  final NativeDownloads? _native;
  StreamSubscription<NativeDownloadEvent>? _nativeEvents;
  AppLifecycleListener? _lifecycle;

  /// The app is leaving, or has left, the screen: iOS must hold the whole
  /// queue rather than just its head.
  bool _handover = false;
  bool _applying = false;
  bool _applyAgain = false;
  double? _speed;
  final Map<String, DateTime> _lastPersist = {};

  /// Episodes whose link is still being looked up. They have no row yet, but
  /// a later episode of the same show must not jump ahead of them.
  final List<({String showKey, int season, int episode})> _resolving = [];

  final Future<LibraryRepository> _repoFuture;
  late final Future<void> _ready;
  LibraryRepository? _repo;

  final _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 20),
    // No receive timeout: a multi-GB body legitimately takes as long as it
    // takes. Stall detection is the byte counter, not a wall clock.
    headers: {'User-Agent': 'Lumen/2.2'},
  ));

  /// Artwork is a side errand — short timeouts, never blocks the video.
  final _art = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 8),
    receiveTimeout: const Duration(seconds: 12),
    headers: {'User-Agent': 'Lumen/2.2'},
  ));

  CancelToken? _cancel;
  String? _activeKey;
  bool _pumping = false;

  /// Keys deleted while their transfer was still open. The writer holds a
  /// buffered [IOSink]: deleting the file from under it does nothing, because
  /// closing the sink flushes and *re-creates* it. So the removal is deferred
  /// to after the sink is closed — see [_run]'s finally.
  final Set<String> _deletedWhileActive = {};

  Future<void> _load() async {
    _repo = await _repoFuture;
    await DownloadPaths.prime();
    final rows = await _repo!.db.downloadsAll();
    var tasks = rows.map(DownloadTask.fromRow).toList();
    // The app died mid-transfer: those rows say 'active' but nothing is
    // moving. Re-queue them so opening the app picks up where it left off —
    // what someone packing for a flight actually wants.
    //
    // On iOS something may well be moving, or have finished, without us; the
    // sync below puts those rows right.
    for (final t in tasks) {
      if (t.status == DownloadStatus.active) {
        await _repo!.db.downloadStatus(t.key, DownloadStatus.queued.name);
      }
    }
    tasks = (await _repo!.db.downloadsAll()).map(DownloadTask.fromRow).toList();
    if (mounted) state = tasks;
    await _syncNative();
    unawaited(sweepOrphans());
    _pump();
  }

  @override
  void dispose() {
    _nativeEvents?.cancel();
    _lifecycle?.dispose();
    super.dispose();
  }

  /// Run [body], which looks up and enqueues one episode, while holding back
  /// later episodes of the same show. Link lookups take seconds and finish in
  /// any order, so without this, tapping episodes 1, 2, 3 could start with 3.
  Future<T> resolvingEpisode<T>({
    required String showKey,
    required int season,
    required int episode,
    required Future<T> Function() body,
  }) async {
    final hold = (showKey: showKey, season: season, episode: episode);
    _resolving.add(hold);
    try {
      return await body();
    } finally {
      _resolving.remove(hold);
      _pump();
    }
  }

  bool _isHeld(DownloadTask t) =>
      t.isEpisode &&
      _resolving.any((r) =>
          r.showKey == t.groupKey &&
          _compareEpisodeNumbers(r.season, r.episode, t.season, t.episode) < 0);

  /// Waiting downloads that may start, in the order they should.
  List<DownloadTask> _runnable() => [
        for (final t in orderQueue(
            state.where((t) => t.status == DownloadStatus.queued)))
          if (!_isHeld(t)) t
      ];

  /// Wait until the manager has read its rows — the offline screen shows a
  /// real state rather than a flash of "nothing downloaded" on cold open.
  Future<void> get ready => _ready;

  DownloadTask? taskFor(String key) {
    for (final t in state) {
      if (t.key == key) return t;
    }
    return null;
  }

  /// Total bytes sitting on disk across every download — the storage number.
  int get usedBytes => state.fold(0, (sum, t) => sum + t.receivedBytes);

  void _patch(String key, DownloadTask Function(DownloadTask) fn) {
    if (!mounted) return;
    state = [for (final t in state) t.key == key ? fn(t) : t];
  }

  /// Add (or restart) a download. The URL is already resolved by the caller.
  Future<void> enqueue({
    required String key,
    required String title,
    String? showTitle,
    required bool isEpisode,
    int? season,
    int? episode,
    required String url,
    String? quality,
    String? showKey,
    String? episodeTitle,
    String? year,
    String? posterUrl,
    String? overview,
    int? runtimeSecs,
  }) async {
    await _ready;
    final file = DownloadPaths.fileNameFor(key, url);
    await _repo!.db.downloadUpsert(
      key: key,
      title: title,
      showTitle: showTitle,
      kind: isEpisode ? 'episode' : 'movie',
      season: season,
      episode: episode,
      url: url,
      file: file,
      status: DownloadStatus.queued.name,
      quality: quality,
      showKey: showKey,
      episodeTitle: episodeTitle,
      year: year,
      posterUrl: posterUrl,
      overview: overview,
      runtimeSecs: runtimeSecs,
    );
    // Restarting: any half-file from a previous attempt is stale.
    await _native?.cancel(key).catchError((Object _) {});
    final abs = DownloadPaths.absolute(file);
    if (abs != null) {
      try {
        final f = File(abs);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
    final rows = await _repo!.db.downloadsAll();
    if (mounted) state = rows.map(DownloadTask.fromRow).toList();
    // Artwork in parallel with the video — a poster that never arrives costs
    // the offline screen a fallback tile, not a download.
    if (posterUrl != null && posterUrl.isNotEmpty) {
      unawaited(_savePoster(key, posterUrl));
    }
    // Asked here, on the first download, so the prompt explains itself.
    unawaited(_native?.askToNotify().catchError((Object _) {}));
    _pump();
  }

  /// Fetch one poster into `<downloads>/art` so the offline library has real
  /// artwork with the network off. Small (a few tens of KB), best-effort, and
  /// skipped entirely when the file is already there.
  Future<void> _savePoster(String key, String url) async {
    try {
      final name = DownloadPaths.posterNameFor(key);
      final dir = await DownloadPaths.artDir();
      final f = File('${dir.path}/$name');
      if (!await f.exists() || await f.length() < 512) {
        final res = await _art.get<List<int>>(url,
            options: Options(responseType: ResponseType.bytes));
        final bytes = res.data;
        if (bytes == null || bytes.length < 512) return;
        await f.writeAsBytes(bytes, flush: true);
      }
      await _repo?.db.downloadPoster(key, name);
      _patch(key, (t) => t.copyWith(poster: name));
    } catch (_) {/* the offline screen falls back to a lettered tile */}
  }

  Future<void> pause(String key) async {
    await _ready;
    if (_activeKey == key) _cancel?.cancel('paused');
    _patch(key, (t) => t.copyWith(status: DownloadStatus.paused));
    await _repo!.db.downloadStatus(key, DownloadStatus.paused.name);
    if (_native != null) {
      await _native.pause(key).catchError((Object _) {});
      _pump();
    }
  }

  Future<void> resume(String key, {String? freshUrl}) async {
    await _ready;
    _patch(
        key, (t) => t.copyWith(status: DownloadStatus.queued, url: freshUrl));
    await _repo!.db
        .downloadStatus(key, DownloadStatus.queued.name, url: freshUrl);
    _pump();
  }

  /// Remove a download. **Synchronous from the user's point of view**: the row
  /// leaves [state] in this turn of the event loop, so the list animates out
  /// on the very next frame, and the row/file cleanup runs behind it.
  ///
  /// Everything after the state edit is best-effort by design — a phone that
  /// is killed mid-cleanup leaves a stray file, which [sweepOrphans] reclaims
  /// on the next launch. What must never happen is the reverse: a row the user
  /// deleted still sitting there because a multi-gigabyte unlink was slow.
  void delete(String key) {
    final t = taskFor(key);
    if (mounted) {
      state = [
        for (final x in state)
          if (x.key != key) x
      ];
    }
    unawaited(_purge(key, t));
  }

  Future<void> _purge(String key, DownloadTask? t) async {
    try {
      await _ready;
      if (_activeKey == key) {
        // The writer still owns the file; let [_run] unlink it once its sink
        // is closed, or the flush would immediately re-create it.
        _deletedWhileActive.add(key);
        _cancel?.cancel('deleted');
      } else {
        await _native?.cancel(key).catchError((Object _) {});
        await _deleteFilesFor(t ?? taskFor(key), key);
      }
      await _repo!.db.downloadDelete(key);
      if (_native != null) _pump();
    } catch (_) {
      /* the row is already gone from the UI; disk sweep catches up */
    }
  }

  /// Unlink the video and its poster. Both are resolved against the *current*
  /// container, which is the whole reason downloads stopped being deletable in
  /// v2.1 — the stored absolute path pointed at a container iOS had already
  /// retired, so the unlink silently succeeded against nothing.
  Future<void> _deleteFilesFor(DownloadTask? t, String key) async {
    Future<void> rm(String? abs) async {
      if (abs == null) return;
      try {
        final f = File(abs);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }

    if (t != null && t.file.isNotEmpty) await rm(DownloadPaths.absolute(t.file));
    await rm(DownloadPaths.art(t?.poster));
    // The poster may exist on disk even when the row never recorded it — the
    // fetch can land after the row was read, or before the update committed.
    await rm(DownloadPaths.art(DownloadPaths.posterNameFor(key)));
  }

  /// Delete every download at once — the "reclaim the whole thing" control.
  void deleteAll() {
    final snapshot = List<DownloadTask>.from(state);
    if (mounted) state = const [];
    unawaited(() async {
      for (final t in snapshot) {
        await _purge(t.key, t);
      }
      await sweepOrphans();
    }());
  }

  /// Delete every file in the downloads directory that no row claims.
  ///
  /// This is not hygiene, it is repair: v2.1 stored absolute paths, so after
  /// an iOS app update Delete unlinked a path in a container that no longer
  /// existed and the real file stayed forever — invisible, unreachable, and
  /// counted against the user's storage. One pass at launch gives those bytes
  /// back.
  Future<int> sweepOrphans() async {
    var freed = 0;
    try {
      final dir = await DownloadPaths.dir();
      final art = await DownloadPaths.artDir();
      final keep = <String>{
        for (final t in state) ...[
          if (t.file.isNotEmpty) t.file,
          if (t.poster != null) t.poster!,
          DownloadPaths.posterNameFor(t.key),
        ],
      };
      Future<void> sweep(Directory d) async {
        if (!await d.exists()) return;
        await for (final e in d.list(followLinks: false)) {
          if (e is! File) continue;
          final name = e.uri.pathSegments.last;
          if (keep.contains(name)) continue;
          try {
            freed += await e.length();
            await e.delete();
          } catch (_) {}
        }
      }

      await sweep(dir);
      await sweep(art);
    } catch (_) {}
    return freed;
  }

  /// A finished download's playable local path, or null. Existence-checked so
  /// a file removed outside the app (Files app, disk cleanup) can never be
  /// handed to the player.
  Future<String?> playablePath(String key) async {
    await _ready;
    final row = await _repo!.db.downloadByKey(key);
    if (row == null || '${row['status']}' != DownloadStatus.done.name) {
      return null;
    }
    final task = DownloadTask.fromRow(row);
    final path = task.path;
    if (path != null && await File(path).exists()) return path;
    // The file is genuinely gone — reflect reality rather than a phantom
    // "Downloaded". (Before v7 this fired after every app update, because the
    // stored path pointed into the previous container; it now only fires when
    // something outside the app really removed the file.)
    await _repo!.db.downloadDelete(key);
    if (mounted) {
      state = [
        for (final x in state)
          if (x.key != key) x
      ];
    }
    return null;
  }

  /// Sync answer to "is this key playable offline right now?" — cheap enough
  /// for a card badge. The authoritative, disk-checked answer is
  /// [playablePath]; this is the render-time hint.
  bool isReady(String key) => taskFor(key)?.isReady ?? false;

  // ---- iOS: the system moves the bytes ------------------------------------

  void _onLifecycle(AppLifecycleState s) {
    final leaving = s != AppLifecycleState.resumed;
    if (leaving == _handover) return;
    _handover = leaving;
    // Back on screen: results may have landed while Dart was suspended.
    unawaited(leaving
        ? _applyNative()
        : _ready.then((_) => _syncNative()).then((_) => _pump()));
  }

  /// Bring rows in line with what iOS did while nobody was listening.
  Future<void> _syncNative() async {
    final native = _native;
    if (native == null) return;
    try {
      final snap = await native.sync();
      for (final e in snap.events) {
        await _applyResult(e);
      }
      await _markActive({for (final r in snap.running) r.key});
      for (final r in snap.running) {
        _patch(r.key,
            (t) => t.copyWith(receivedBytes: r.received, totalBytes: r.total));
      }
    } catch (_) {/* channel missing: rows stay queued, nothing is lost */}
  }

  /// Rows iOS is transferring are active; any other active row is waiting.
  Future<void> _markActive(Set<String> running) async {
    for (final t in List.of(state)) {
      final isRunning = running.contains(t.key);
      final next = switch (t.status) {
        DownloadStatus.queued when isRunning => DownloadStatus.active,
        DownloadStatus.active when !isRunning => DownloadStatus.queued,
        _ => null,
      };
      if (next == null) continue;
      _patch(t.key, (x) => x.copyWith(status: next));
      await _repo!.db.downloadStatus(t.key, next.name);
    }
  }

  void _onNativeEvent(NativeDownloadEvent e) {
    unawaited(() async {
      await _ready;
      if (e.kind != NativeDownloadEventKind.progress) {
        await _applyResult(e);
        _pump();
        return;
      }
      final t = taskFor(e.key);
      // A last progress event can trail a pause or a delete.
      if (t == null ||
          (t.status != DownloadStatus.active &&
              t.status != DownloadStatus.queued)) {
        return;
      }
      _speed = e.bytesPerSecond ?? _speed;
      final now = DateTime.now();
      final last = _lastPersist[e.key];
      _patch(
          e.key,
          (x) => x.copyWith(
              status: DownloadStatus.active,
              receivedBytes: e.received,
              totalBytes: e.total));
      if (last == null || now.difference(last).inSeconds >= 2) {
        _lastPersist[e.key] = now;
        await _repo!.db.downloadProgress(e.key,
            receivedBytes: e.received, totalBytes: e.total);
      }
    }());
  }

  Future<void> _applyResult(NativeDownloadEvent e) async {
    _lastPersist.remove(e.key);
    final done = e.kind == NativeDownloadEventKind.done;
    final status = done ? DownloadStatus.done : DownloadStatus.error;
    // Patched before the first await, so the pump never offers a finished
    // download back to iOS.
    _patch(
        e.key,
        (t) => done
            ? t.copyWith(
                status: status,
                receivedBytes: e.received,
                totalBytes: e.received)
            : t.copyWith(status: status, error: e.error));
    if (done) {
      await _repo!.db.downloadProgress(e.key,
          receivedBytes: e.received, totalBytes: e.received);
    }
    await _repo!.db.downloadStatus(e.key, status.name, error: e.error);
    await _native!.ack(e.key);
  }

  /// Hand iOS the queue as it stands. Calls made while one is in flight
  /// collapse into a single follow-up with the latest queue.
  Future<void> _applyNative() async {
    if (_applying) {
      _applyAgain = true;
      return;
    }
    _applying = true;
    try {
      await _ready;
      do {
        _applyAgain = false;
        final active = orderQueue(
            state.where((t) => t.status == DownloadStatus.active));
        final waiting = _runnable();
        final delays = handoverDelays(
          count: waiting.length,
          hasActive: active.isNotEmpty,
          received: active.firstOrNull?.receivedBytes ?? 0,
          total: active.firstOrNull?.totalBytes,
          bytesPerSecond: _speed,
        );
        NativeDownloadItem item(DownloadTask t, Duration delay) =>
            NativeDownloadItem(
              key: t.key,
              url: t.url,
              file: t.file,
              title: t.isEpisode ? (t.showTitle ?? t.title) : t.title,
              detail: t.isEpisode ? t.title : (t.year ?? ''),
              delay: _handover ? delay : Duration.zero,
            );
        final running = await _native!.apply([
          for (final t in active) item(t, Duration.zero),
          for (final (i, t) in waiting.indexed) item(t, delays[i]),
        ], handover: _handover);
        await _markActive(running);
      } while (_applyAgain && mounted);
    } catch (_) {/* rows stay queued; the next change tries again */
    } finally {
      _applying = false;
    }
  }

  // ---- The pump: one transfer at a time -----------------------------------

  Future<void> _pump() async {
    if (_native != null) return _applyNative();
    if (_pumping) return;
    _pumping = true;
    try {
      while (mounted) {
        final next = _runnable().firstOrNull;
        if (next == null) return;
        await _run(next);
      }
    } finally {
      _pumping = false;
    }
  }

  Future<void> _run(DownloadTask t) async {
    final abs = DownloadPaths.absolute(t.file);
    if (abs == null) {
      const msg = 'Could not open storage for this download';
      await _repo!.db
          .downloadStatus(t.key, DownloadStatus.error.name, error: msg);
      _patch(
          t.key, (x) => x.copyWith(status: DownloadStatus.error, error: msg));
      return;
    }
    _activeKey = t.key;
    _cancel = CancelToken();
    _patch(t.key, (x) => x.copyWith(status: DownloadStatus.active));
    await _repo!.db.downloadStatus(t.key, DownloadStatus.active.name);

    final file = File(abs);
    var start = 0;
    try {
      if (await file.exists()) start = await file.length();
    } catch (_) {}

    IOSink? sink;
    try {
      final res = await _dio.get<ResponseBody>(
        t.url,
        cancelToken: _cancel,
        options: Options(
          responseType: ResponseType.stream,
          headers: {if (start > 0) 'range': 'bytes=$start-'},
          validateStatus: (s) => s != null && s < 400,
        ),
      );
      // 206 = the server honoured the Range; anything else restarts at zero.
      if (res.statusCode != 206) {
        start = 0;
      }
      final lenHeader = res.headers.value('content-length');
      final total =
          lenHeader == null ? null : start + (int.tryParse(lenHeader) ?? 0);

      await file.parent.create(recursive: true);
      sink = file.openWrite(mode: start > 0 ? FileMode.append : FileMode.write);

      var received = start;
      var lastPersist = DateTime.now();
      var lastNotify = DateTime.now();
      await for (final chunk in res.data!.stream) {
        sink.add(chunk);
        received += chunk.length;
        final now = DateTime.now();
        // UI at ~4 Hz, DB every 2 s — a byte stream must not become a
        // setState storm or a write-per-chunk on the single DB connection.
        if (now.difference(lastNotify).inMilliseconds >= 250) {
          lastNotify = now;
          _patch(t.key,
              (x) => x.copyWith(receivedBytes: received, totalBytes: total));
        }
        if (now.difference(lastPersist).inSeconds >= 2) {
          lastPersist = now;
          await _repo!.db.downloadProgress(t.key,
              receivedBytes: received, totalBytes: total);
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;

      // Deleted mid-transfer: the row is already gone from state and the DB —
      // finishing the write would resurrect the bytes but nothing else.
      if (_deletedWhileActive.contains(t.key)) return;

      await _repo!.db
          .downloadProgress(t.key, receivedBytes: received, totalBytes: total);
      await _repo!.db.downloadStatus(t.key, DownloadStatus.done.name);
      _patch(
          t.key,
          (x) => x.copyWith(
              status: DownloadStatus.done,
              receivedBytes: received,
              totalBytes: total ?? received));
    } on DioException catch (e) {
      // Deliberate cancellation (pause / delete) is not an error; the status
      // was already written by whoever cancelled.
      if (e.type != DioExceptionType.cancel) {
        final code = e.response?.statusCode;
        // Debrid links expire. Say so, so retry-with-a-fresh-link is the
        // obvious next step instead of a mystery failure.
        final msg = (code == 403 || code == 404 || code == 410)
            ? 'Link expired — retry to fetch a fresh one'
            : 'Network error — retry when you\'re back online';
        await _repo!.db
            .downloadStatus(t.key, DownloadStatus.error.name, error: msg);
        _patch(
            t.key, (x) => x.copyWith(status: DownloadStatus.error, error: msg));
      } else if (!_deletedWhileActive.contains(t.key)) {
        // Persist whatever arrived before the cancel, so resume is accurate.
        try {
          final len = await file.length();
          await _repo!.db.downloadProgress(t.key, receivedBytes: len);
          _patch(t.key, (x) => x.copyWith(receivedBytes: len));
        } catch (_) {}
      }
    } catch (e) {
      const msg = 'Could not save the file';
      await _repo!.db
          .downloadStatus(t.key, DownloadStatus.error.name, error: msg);
      _patch(
          t.key, (x) => x.copyWith(status: DownloadStatus.error, error: msg));
    } finally {
      try {
        await sink?.close();
      } catch (_) {}
      _activeKey = null;
      _cancel = null;
      // Now — and only now — is the file actually ours to unlink.
      if (_deletedWhileActive.remove(t.key)) {
        await _deleteFilesFor(t, t.key);
      }
    }
  }
}

final downloadManagerProvider =
    StateNotifierProvider<DownloadManager, List<DownloadTask>>(
        (ref) => DownloadManager(ref.watch(repositoryProvider.future),
            native: Platform.isIOS ? NativeDownloads() : null));

/// The offline library, grouped for browsing. Recomputed only when the task
/// list changes identity, which the manager does on real edits (and at ~4 Hz
/// while a transfer runs — cheap for the tens of rows this ever holds).
final downloadLibraryProvider = Provider<DownloadLibrary>(
    (ref) => DownloadLibrary.from(ref.watch(downloadManagerProvider)));

/// Completes once the manager has read its rows off disk.
///
/// The manager's state starts empty, which is indistinguishable from "nothing
/// is downloaded" — so without this the offline screen opened on a flash of
/// "Nothing downloaded yet" before the user's library appeared. On the one
/// screen that has to be trustworthy when everything else is unavailable,
/// that is the worst possible first frame.
final downloadsReadyProvider = FutureProvider<bool>((ref) async {
  await ref.watch(downloadManagerProvider.notifier).ready;
  return true;
});

/// One title's download row (null = not downloaded), for buttons and badges.
final downloadForKeyProvider =
    Provider.family<DownloadTask?, String>((ref, key) {
  for (final t in ref.watch(downloadManagerProvider)) {
    if (t.key == key) return t;
  }
  return null;
});

/// Every key that is ready to play offline. Cards watch this one set rather
/// than a family-per-card, so a shelf of 30 posters costs one subscription.
final downloadedKeysProvider = Provider<Set<String>>((ref) {
  if (!downloadsSupported) return const <String>{};
  return {
    for (final t in ref.watch(downloadManagerProvider))
      if (t.isReady) t.key,
  };
});

/// Title-level "has an offline copy", for artwork badges.
///
/// Movies land here as `movie:<tk>`; a show lands as the bare `<tk>` as soon
/// as ONE of its episodes is downloaded — a poster is the show, and the honest
/// thing to tell someone scrolling a shelf is that part of it is on the
/// device. The two namespaces cannot collide (movie keys carry the prefix).
final downloadedTitleKeysProvider = Provider<Set<String>>((ref) {
  // Cards watch this on EVERY platform, including the TV boxes where
  // downloads don't exist. Returning early without touching the manager keeps
  // a 2 GB Google TV from opening the downloads table and creating a storage
  // directory at first paint, for a feature it can never use.
  if (!downloadsSupported) return const <String>{};
  final out = <String>{};
  for (final t in ref.watch(downloadManagerProvider)) {
    if (!t.isReady) continue;
    if (t.isEpisode) {
      final k = t.showKey ?? titleKey(t.showTitle ?? t.title);
      if (k.isNotEmpty) out.add(k);
    } else {
      out.add(t.key);
    }
  }
  return out;
});

/// Does [rawName] have something playable offline? Handles both shapes so
/// callers don't have to know which key space a card belongs to.
bool hasOfflineCopy(Set<String> titleKeys, String rawName,
    {required bool isShow}) {
  final k = titleKey(rawName);
  if (k.isEmpty) return false;
  return isShow ? titleKeys.contains(k) : titleKeys.contains('movie:$k');
}

/// The user's size preference. Read from settings; medium by default.
final downloadQualityProvider = FutureProvider<DownloadQuality>((ref) async {
  ref.watch(downloadQualityRevProvider);
  final repo = await ref.watch(repositoryProvider.future);
  return DownloadQuality.parse(await repo.getSetting('download_quality'));
});

final downloadQualityRevProvider = StateProvider<int>((ref) => 0);

Future<void> setDownloadQuality(WidgetRef ref, DownloadQuality q) async {
  final repo = await ref.read(repositoryProvider.future);
  await repo.setSetting('download_quality', q.name);
  ref.read(downloadQualityRevProvider.notifier).state++;
}

// ---------------------------------------------------------------------------
// Resolve-and-enqueue helpers (widget layer — a WidgetRef exists here).
// ---------------------------------------------------------------------------

/// Resolve the URL a download should fetch: debrid at the user's chosen
/// quality tier first, the direct IPTV file as fallback. Null when neither
/// yields anything.
Future<({String url, String? quality})?> _resolveDownloadUrl(
  WidgetRef ref, {
  required String title,
  bool isShow = false,
  int? season,
  int? episode,
  String? iptvUrl,
}) async {
  try {
    final rdOn = await ref
        .read(rdEnabledProvider.future)
        .catchError((Object _) => false);
    if (rdOn) {
      final q = await ref.read(downloadQualityProvider.future);
      final imdb = await imdbIdForTitle(ref, title, isShow: isShow);
      if (imdb != null) {
        final svc = await ref.read(realDebridServiceProvider.future);
        final list = await svc
            .streams(imdb, season: season, episode: episode)
            .timeout(const Duration(seconds: 15));
        final pick = RealDebridService.pickForDownload(list, q,
            isEpisode: season != null && episode != null);
        if (pick != null && pick.url.isNotEmpty) {
          return (url: pick.url, quality: '${pick.quality} · ${q.label}');
        }
      }
    }
  } catch (_) {/* fall through to IPTV */}
  if (iptvUrl != null && iptvUrl.isNotEmpty) {
    return (url: iptvUrl, quality: 'IPTV');
  }
  return null;
}

/// The handful of fields the offline library needs to render a title with the
/// network off. Gathered at download time from whatever the calling screen
/// already has — no extra lookups, and every field optional.
class DownloadMeta {
  const DownloadMeta({
    this.posterUrl,
    this.year,
    this.overview,
    this.runtimeSecs,
  });

  final String? posterUrl;
  final String? year;
  final String? overview;
  final int? runtimeSecs;

  /// Synopses are for a one-glance offline row, not an archive: two lines of
  /// text, capped so a library of 200 episodes stays kilobytes.
  String? get trimmedOverview {
    final o = overview?.trim();
    if (o == null || o.isEmpty) return null;
    return o.length <= 240 ? o : '${o.substring(0, 237)}…';
  }
}

/// Start downloading a movie. Returns a short human status for a snackbar.
Future<String> startMovieDownload(
  WidgetRef ref,
  StreamItem item, {
  DownloadMeta meta = const DownloadMeta(),
}) async {
  final title = cleanTitle(item.name).title;
  final key = movieKey(item.name);
  final iptv =
      (item.url.isNotEmpty && !item.url.startsWith('tmdb:')) ? item.url : null;
  final r = await _resolveDownloadUrl(ref, title: title, iptvUrl: iptv);
  if (r == null) return 'No downloadable stream found for "$title".';
  await ref.read(downloadManagerProvider.notifier).enqueue(
        key: key,
        title: title,
        isEpisode: false,
        url: r.url,
        quality: r.quality,
        year: meta.year,
        posterUrl: meta.posterUrl ?? item.logo,
        overview: meta.trimmedOverview,
        runtimeSecs: meta.runtimeSecs,
      );
  return 'Downloading "$title" (${r.quality ?? 'auto'})…';
}

/// Start downloading one episode of a show.
Future<String> startEpisodeDownload(
  WidgetRef ref, {
  required String showName,
  required String episodeTitle,
  required int season,
  required int episode,
  String? iptvUrl,
  DownloadMeta meta = const DownloadMeta(),
}) async {
  final show = cleanTitle(showName).title;
  final key = epKey(showName, season, episode);
  final mgr = ref.read(downloadManagerProvider.notifier);
  return mgr.resolvingEpisode(
    showKey: titleKey(showName),
    season: season,
    episode: episode,
    body: () async {
      final r = await _resolveDownloadUrl(ref,
          title: show,
          isShow: true,
          season: season,
          episode: episode,
          iptvUrl: iptvUrl);
      if (r == null) return 'No downloadable stream found for this episode.';
      await mgr.enqueue(
            key: key,
            title: 'S$season E$episode · $episodeTitle',
            showTitle: show,
            isEpisode: true,
            season: season,
            episode: episode,
            url: r.url,
            quality: r.quality,
            showKey: titleKey(showName),
            episodeTitle: episodeTitle,
            year: meta.year,
            posterUrl: meta.posterUrl,
            overview: meta.trimmedOverview,
            runtimeSecs: meta.runtimeSecs,
          );
      return 'Downloading S$season E$episode (${r.quality ?? 'auto'})…';
    },
  );
}

/// Retry a failed task, resolving a FRESH link first (debrid links expire —
/// re-fetching the dead one would fail identically).
Future<void> retryDownload(WidgetRef ref, DownloadTask t) async {
  final r = await _resolveDownloadUrl(
    ref,
    title: t.isEpisode ? (t.showTitle ?? t.title) : t.title,
    isShow: t.isEpisode,
    season: t.season,
    episode: t.episode,
  );
  await ref
      .read(downloadManagerProvider.notifier)
      .resume(t.key, freshUrl: r?.url);
}
