import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/state/downloads.dart';

/// The offline library: how rows become a browsable library, and the two
/// identity rules the v2.1 downloads flow got wrong —
///
///  * a stored path must never be absolute (iOS moves the app container on
///    every update, which made every download unfindable *and* undeletable);
///  * an episode must resolve to its show, or the offline screen is a flat
///    pile of "S2 E7" rows from three different series.
void main() {
  DownloadTask task({
    required String key,
    required String title,
    String? showTitle,
    bool isEpisode = false,
    int? season,
    int? episode,
    String? showKey,
    DownloadStatus status = DownloadStatus.done,
    int bytes = 1000,
    int createdAt = 0,
    String? poster,
  }) =>
      DownloadTask(
        key: key,
        title: title,
        showTitle: showTitle,
        isEpisode: isEpisode,
        season: season,
        episode: episode,
        url: 'http://x',
        file: '${key.replaceAll(RegExp(r'[^a-z0-9]+'), '_')}.mkv',
        status: status,
        receivedBytes: bytes,
        createdAt: createdAt,
        showKey: showKey,
        poster: poster,
      );

  group('row → task', () {
    test('a legacy absolute path is reduced to its file name', () {
      final t = DownloadTask.fromRow(const {
        'key': 'movie:heat',
        'title': 'Heat',
        'kind': 'movie',
        'url': 'http://x/heat.mkv',
        // What v2.1 wrote — and what stopped resolving the moment iOS handed
        // the app a new container UUID.
        'path':
            '/var/mobile/Containers/Data/Application/OLD-UUID/Library/Application Support/downloads/movie_heat.mkv',
        'file': null,
        'status': 'done',
        'received_bytes': 10,
      });
      expect(t.file, 'movie_heat.mkv');
      expect(t.file.contains('/'), isFalse,
          reason: 'a container-scoped path can never be persisted again');
    });

    test('the v7 file column wins over a stale path', () {
      final t = DownloadTask.fromRow(const {
        'key': 'movie:heat',
        'title': 'Heat',
        'kind': 'movie',
        'url': 'u',
        'path': '/somewhere/else/wrong.mkv',
        'file': 'movie_heat.mkv',
        'status': 'done',
        'received_bytes': 10,
      });
      expect(t.file, 'movie_heat.mkv');
    });

    test('metadata round-trips for the offline screen', () {
      final t = DownloadTask.fromRow(const {
        'key': 'severance|s1e4',
        'title': 'S1 E4 · The You You Are',
        'show_title': 'Severance',
        'kind': 'episode',
        'season': 1,
        'episode': 4,
        'url': 'u',
        'file': 'f.mkv',
        'status': 'done',
        'received_bytes': 10,
        'show_key': 'severance',
        'episode_title': 'The You You Are',
        'year': '2022',
        'poster': 'severance.jpg',
        'poster_url': 'http://img/severance.jpg',
        'overview': 'Mark leads his team.',
        'runtime_secs': 2400,
      });
      expect(t.isEpisode, isTrue);
      expect(t.groupKey, 'severance');
      expect(t.episodeTitle, 'The You You Are');
      expect(t.year, '2022');
      expect(t.runtimeSecs, 2400);
    });
  });

  group('DownloadLibrary', () {
    test('splits movies, shows and unfinished work', () {
      final lib = DownloadLibrary.from([
        task(key: 'movie:heat', title: 'Heat'),
        task(
            key: 'severance|s1e1',
            title: 'S1 E1',
            showTitle: 'Severance',
            isEpisode: true,
            season: 1,
            episode: 1,
            showKey: 'severance'),
        task(
            key: 'movie:dune',
            title: 'Dune',
            status: DownloadStatus.active,
            bytes: 5),
      ]);
      expect(lib.movies.map((m) => m.title), ['Heat']);
      expect(lib.shows.map((s) => s.title), ['Severance']);
      expect(lib.pending.map((p) => p.title), ['Dune']);
      expect(lib.readyCount, 2,
          reason: 'one film plus one episode are watchable offline');
    });

    test('episodes of one show collapse into a single entry, in order', () {
      final lib = DownloadLibrary.from([
        for (final (s, e) in [(2, 3), (1, 2), (1, 1), (2, 1)])
          task(
              key: 'severance|s${s}e$e',
              title: 'S$s E$e',
              showTitle: 'Severance',
              isEpisode: true,
              season: s,
              episode: e,
              showKey: 'severance'),
      ]);
      expect(lib.shows.length, 1);
      final eps = lib.shows.single.episodes;
      expect([for (final e in eps) '${e.season}x${e.episode}'],
          ['1x1', '1x2', '2x1', '2x3']);
      expect(lib.shows.single.seasonSummary, '2 seasons · 4 episodes');
    });

    test('a show with no show_key still groups, via its title', () {
      // Rows written before v7 carry no show key — the offline screen must
      // still put them under one heading rather than one per episode.
      final lib = DownloadLibrary.from([
        for (var e = 1; e <= 2; e++)
          task(
              key: 'the wire|s1e$e',
              title: 'S1 E$e',
              showTitle: 'The Wire',
              isEpisode: true,
              season: 1,
              episode: e),
      ]);
      expect(lib.shows.length, 1);
      expect(lib.shows.single.episodes.length, 2);
    });

    test('newest download leads each section', () {
      final lib = DownloadLibrary.from([
        task(key: 'movie:a', title: 'A', createdAt: 100),
        task(key: 'movie:b', title: 'B', createdAt: 300),
        task(key: 'movie:c', title: 'C', createdAt: 200),
      ]);
      expect(lib.movies.map((m) => m.title), ['B', 'C', 'A']);
    });

    test('a show falls back to any episode that saved a poster', () {
      final lib = DownloadLibrary.from([
        task(
            key: 'severance|s1e1',
            title: 'S1 E1',
            showTitle: 'Severance',
            isEpisode: true,
            season: 1,
            episode: 1,
            showKey: 'severance'),
        task(
            key: 'severance|s1e2',
            title: 'S1 E2',
            showTitle: 'Severance',
            isEpisode: true,
            season: 1,
            episode: 2,
            showKey: 'severance',
            poster: 'severance.jpg'),
      ]);
      expect(lib.shows.single.poster, 'severance.jpg');
    });

    test('bytes are summed across everything, finished or not', () {
      final lib = DownloadLibrary.from([
        task(key: 'movie:a', title: 'A', bytes: 100),
        task(
            key: 'movie:b',
            title: 'B',
            bytes: 40,
            status: DownloadStatus.active),
      ]);
      expect(lib.usedBytes, 140);
    });
  });

  group('hasOfflineCopy', () {
    test('movies match on the namespaced key, shows on the bare one', () {
      const keys = {'movie:heat', 'severance'};
      expect(hasOfflineCopy(keys, 'Heat', isShow: false), isTrue);
      expect(hasOfflineCopy(keys, 'Severance', isShow: true), isTrue);
      // The two namespaces must not leak into one another.
      expect(hasOfflineCopy(keys, 'Heat', isShow: true), isFalse);
      expect(hasOfflineCopy(keys, 'Severance', isShow: false), isFalse);
    });

    test('raw provider names converge on the same key as clean ones', () {
      const keys = {'movie:heat'};
      expect(
          hasOfflineCopy(keys, 'EN - Heat (1995) [MULTI-SUB]', isShow: false),
          isTrue);
    });

    test('a title with no identity never claims a download', () {
      expect(hasOfflineCopy(const {'movie:'}, '   ', isShow: false), isFalse);
    });
  });

  group('file names', () {
    test('stable per key, so a resumed transfer finds its half-file', () {
      final a = DownloadPaths.fileNameFor('movie:heat', 'http://a/x.mkv');
      final b = DownloadPaths.fileNameFor('movie:heat', 'http://b/y.mkv?t=1');
      expect(a, 'movie_heat.mkv');
      expect(b, 'movie_heat.mkv');
    });

    test('keeps the source extension as a demuxer hint', () {
      expect(DownloadPaths.fileNameFor('movie:x', 'http://a/f.avi'),
          endsWith('.avi'));
      expect(DownloadPaths.fileNameFor('movie:x', 'http://a/nodots'),
          endsWith('.mp4'));
    });

    test('never contains a path separator', () {
      final n = DownloadPaths.fileNameFor('show/name|s1e1', 'http://a/f.mkv');
      expect(n.contains('/'), isFalse);
    });
  });
}
