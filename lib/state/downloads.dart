import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../data/models/models.dart';
import '../data/repositories/library_repository.dart';
import '../data/sources/realdebrid_service.dart';
import '../shared/title_keys.dart';
import '../shared/title_utils.dart';
import 'providers.dart';

/// Offline downloads (macOS / iOS): fetch a resolved stream to local storage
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
/// to first-completed-file and easier to reason about.

/// Where downloads exist as a product surface. The ask is desktop-and-pocket
/// offline viewing; TV boxes have neither the storage habits nor the UI for
/// managing gigabytes of files.
bool get downloadsSupported => Platform.isMacOS || Platform.isIOS;

/// Where a task is in its life. Stored as the string name in the DB.
enum DownloadStatus { queued, active, paused, done, error }

class DownloadTask {
  const DownloadTask({
    required this.key,
    required this.title,
    this.showTitle,
    required this.isEpisode,
    this.season,
    this.episode,
    required this.url,
    required this.path,
    required this.status,
    this.error,
    this.quality,
    this.receivedBytes = 0,
    this.totalBytes,
    this.createdAt = 0,
  });

  final String key; // movie:<tk> or <tk>|s{n}e{n} — the progress key space
  final String title; // display: movie title, or "S1E4 · Episode name"
  final String? showTitle; // episodes only
  final bool isEpisode;
  final int? season;
  final int? episode;
  final String url;
  final String path;
  final DownloadStatus status;
  final String? error;
  final String? quality;
  final int receivedBytes;
  final int? totalBytes;
  final int createdAt;

  double? get fraction => (totalBytes == null || totalBytes! <= 0)
      ? null
      : (receivedBytes / totalBytes!).clamp(0.0, 1.0);

  DownloadTask copyWith({
    DownloadStatus? status,
    String? error,
    String? url,
    int? receivedBytes,
    int? totalBytes,
  }) =>
      DownloadTask(
        key: key,
        title: title,
        showTitle: showTitle,
        isEpisode: isEpisode,
        season: season,
        episode: episode,
        url: url ?? this.url,
        path: path,
        status: status ?? this.status,
        error: error,
        quality: quality,
        receivedBytes: receivedBytes ?? this.receivedBytes,
        totalBytes: totalBytes ?? this.totalBytes,
        createdAt: createdAt,
      );

  static DownloadTask fromRow(Map<String, Object?> r) => DownloadTask(
        key: r['key'] as String,
        title: r['title'] as String,
        showTitle: r['show_title'] as String?,
        isEpisode: '${r['kind']}' == 'episode',
        season: r['season'] as int?,
        episode: r['episode'] as int?,
        url: r['url'] as String,
        path: r['path'] as String,
        status: DownloadStatus.values.firstWhere(
            (s) => s.name == '${r['status']}',
            orElse: () => DownloadStatus.error),
        error: r['error'] as String?,
        quality: r['quality'] as String?,
        receivedBytes: (r['received_bytes'] as int?) ?? 0,
        totalBytes: r['total_bytes'] as int?,
        createdAt: (r['created_at'] as int?) ?? 0,
      );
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
  DownloadManager(this._repoFuture) : super(const []) {
    _ready = _load();
  }

  final Future<LibraryRepository> _repoFuture;
  late final Future<void> _ready;
  LibraryRepository? _repo;

  final _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 20),
    // No receive timeout: a multi-GB body legitimately takes as long as it
    // takes. Stall detection is the byte counter, not a wall clock.
    headers: {'User-Agent': 'Lumen/2.1'},
  ));

  CancelToken? _cancel;
  String? _activeKey;
  bool _pumping = false;

  Future<void> _load() async {
    _repo = await _repoFuture;
    final rows = await _repo!.db.downloadsAll();
    var tasks = rows.map(DownloadTask.fromRow).toList();
    // The app died mid-transfer: those rows say 'active' but nothing is
    // moving. Re-queue them so opening the app picks up where it left off —
    // what someone packing for a flight actually wants.
    for (final t in tasks) {
      if (t.status == DownloadStatus.active) {
        await _repo!.db.downloadStatus(t.key, DownloadStatus.queued.name);
      }
    }
    tasks = (await _repo!.db.downloadsAll()).map(DownloadTask.fromRow).toList();
    if (mounted) state = tasks;
    _pump();
  }

  DownloadTask? taskFor(String key) {
    for (final t in state) {
      if (t.key == key) return t;
    }
    return null;
  }

  /// Total bytes sitting on disk across every download — the storage number.
  int get usedBytes =>
      state.fold(0, (sum, t) => sum + t.receivedBytes);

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
  }) async {
    await _ready;
    final dir = await _downloadsDir();
    final path = '${dir.path}/${_fileNameFor(key, url)}';
    await _repo!.db.downloadUpsert(
      key: key,
      title: title,
      showTitle: showTitle,
      kind: isEpisode ? 'episode' : 'movie',
      season: season,
      episode: episode,
      url: url,
      path: path,
      status: DownloadStatus.queued.name,
      quality: quality,
    );
    // Restarting: any half-file from a previous attempt is stale.
    try {
      final f = File(path);
      if (await f.exists()) await f.delete();
    } catch (_) {}
    final rows = await _repo!.db.downloadsAll();
    if (mounted) state = rows.map(DownloadTask.fromRow).toList();
    _pump();
  }

  Future<void> pause(String key) async {
    await _ready;
    if (_activeKey == key) _cancel?.cancel('paused');
    _patch(key, (t) => t.copyWith(status: DownloadStatus.paused));
    await _repo!.db.downloadStatus(key, DownloadStatus.paused.name);
  }

  Future<void> resume(String key, {String? freshUrl}) async {
    await _ready;
    _patch(
        key,
        (t) =>
            t.copyWith(status: DownloadStatus.queued, url: freshUrl));
    await _repo!.db
        .downloadStatus(key, DownloadStatus.queued.name, url: freshUrl);
    _pump();
  }

  Future<void> delete(String key) async {
    await _ready;
    if (_activeKey == key) _cancel?.cancel('deleted');
    final t = taskFor(key);
    if (t != null) {
      try {
        final f = File(t.path);
        if (await f.exists()) await f.delete();
      } catch (_) {/* the row still goes — a stray file is re-usable space */}
    }
    await _repo!.db.downloadDelete(key);
    if (mounted) state = [for (final x in state) if (x.key != key) x];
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
    final path = '${row['path']}';
    if (await File(path).exists()) return path;
    // The file is gone — reflect reality rather than a phantom "Downloaded".
    await _repo!.db.downloadDelete(key);
    if (mounted) state = [for (final x in state) if (x.key != key) x];
    return null;
  }

  // ---- The pump: one transfer at a time -----------------------------------

  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    try {
      while (mounted) {
        DownloadTask? next;
        for (final t in state) {
          if (t.status == DownloadStatus.queued) {
            next = t;
            break;
          }
        }
        if (next == null) return;
        await _run(next);
      }
    } finally {
      _pumping = false;
    }
  }

  Future<void> _run(DownloadTask t) async {
    _activeKey = t.key;
    _cancel = CancelToken();
    _patch(t.key, (x) => x.copyWith(status: DownloadStatus.active));
    await _repo!.db.downloadStatus(t.key, DownloadStatus.active.name);

    final file = File(t.path);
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
      sink = file.openWrite(
          mode: start > 0 ? FileMode.append : FileMode.write);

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
          _patch(
              t.key,
              (x) => x.copyWith(
                  receivedBytes: received, totalBytes: total));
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
        _patch(t.key,
            (x) => x.copyWith(status: DownloadStatus.error, error: msg));
      } else {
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
    }
  }

  static Future<Directory> _downloadsDir() async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory('${base.path}/downloads');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// A filesystem-safe name that stays stable per key (so resume finds its
  /// half-file) and keeps the source extension (so the player's demuxer gets
  /// its usual hint).
  static String _fileNameFor(String key, String url) {
    final safe = key.replaceAll(RegExp(r'[^a-z0-9]+'), '_');
    var ext = '.mp4';
    final path = Uri.tryParse(url)?.path ?? '';
    final dot = path.lastIndexOf('.');
    if (dot > 0 && path.length - dot <= 5) ext = path.substring(dot);
    return '$safe$ext';
  }
}

final downloadManagerProvider =
    StateNotifierProvider<DownloadManager, List<DownloadTask>>(
        (ref) => DownloadManager(ref.watch(repositoryProvider.future)));

/// One title's download row (null = not downloaded), for buttons and badges.
final downloadForKeyProvider = Provider.family<DownloadTask?, String>(
    (ref, key) {
  for (final t in ref.watch(downloadManagerProvider)) {
    if (t.key == key) return t;
  }
  return null;
});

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

/// Start downloading a movie. Returns a short human status for a snackbar.
Future<String> startMovieDownload(WidgetRef ref, StreamItem item) async {
  final title = cleanTitle(item.name).title;
  final key = movieKey(item.name);
  final iptv = (item.url.isNotEmpty && !item.url.startsWith('tmdb:'))
      ? item.url
      : null;
  final r = await _resolveDownloadUrl(ref, title: title, iptvUrl: iptv);
  if (r == null) return 'No downloadable stream found for "$title".';
  await ref.read(downloadManagerProvider.notifier).enqueue(
        key: key,
        title: title,
        isEpisode: false,
        url: r.url,
        quality: r.quality,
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
}) async {
  final show = cleanTitle(showName).title;
  final key = epKey(showName, season, episode);
  final r = await _resolveDownloadUrl(ref,
      title: show,
      isShow: true,
      season: season,
      episode: episode,
      iptvUrl: iptvUrl);
  if (r == null) return 'No downloadable stream found for this episode.';
  await ref.read(downloadManagerProvider.notifier).enqueue(
        key: key,
        title: 'S$season E$episode · $episodeTitle',
        showTitle: show,
        isEpisode: true,
        season: season,
        episode: episode,
        url: r.url,
        quality: r.quality,
      );
  return 'Downloading S$season E$episode (${r.quality ?? 'auto'})…';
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
