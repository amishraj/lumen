import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/data/db/app_database.dart';
import 'package:lumen/data/models/models.dart';
import 'package:lumen/data/repositories/library_repository.dart';
import 'package:lumen/data/sources/tmdb_service.dart';
import 'package:lumen/data/sources/trakt_service.dart';
import 'package:lumen/data/sync/apply.dart';
import 'package:lumen/data/title_index.dart';
import 'package:lumen/state/archive.dart';
import 'package:lumen/state/providers.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Finished titles leave My List and Continue Watching, and a finished show
/// comes back when something new airs. The rules live in [decideArchive]; the
/// rest of this file checks that the lists, the sync and Trakt respect them.

AiringEpisode _ep(int s, int e) =>
    (season: s, episode: e, name: 'S${s}E$e', airDate: null);

ShowAirStatus _air({AiringEpisode? last, AiringEpisode? next}) =>
    ShowAirStatus(
        tmdbId: 1,
        status: next == null ? 'Ended' : 'Returning Series',
        last: last,
        next: next);

EpisodeMark _seen(int at) => (watched: true, fraction: 0, updatedAt: at);
EpisodeMark _partWay(int at) => (watched: false, fraction: 0.4, updatedAt: at);

class _FakeTmdb extends TmdbService {
  _FakeTmdb(super.repo, this.air);
  ShowAirStatus? air;
  @override
  Future<bool> get enabled async => true;
  @override
  Future<ShowAirStatus?> airStatus(String showTitle) async => air;
}

/// A Trakt whose watched history is [history]. Search always answers with the
/// wrong film, which is what a bare title search does for a remake.
class _Trakt implements HttpClientAdapter {
  _Trakt(this.history);
  final List<({String title, int year, int id})> history;
  final removed = <Object?>[];

  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? _,
      Future<void>? __) async {
    Object body = const [];
    if (o.path.contains('/search/')) {
      body = [
        {
          'movie': {
            'title': 'x',
            'ids': {'trakt': 999}
          }
        }
      ];
    } else if (o.path.contains('/sync/watched/movies')) {
      body = [
        for (final h in history)
          {
            'last_watched_at': '2020-01-01T00:00:00.000Z',
            'movie': {
              'title': h.title,
              'year': h.year,
              'ids': {'trakt': h.id}
            }
          }
      ];
    } else if (o.path.contains('/sync/history/remove')) {
      final sent = jsonDecode('${o.data}') as Map;
      removed.addAll([for (final m in sent['movies']) m['ids']['trakt']]);
    }
    return ResponseBody.fromString(jsonEncode(body), 200, headers: {
      'content-type': ['application/json']
    });
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  group('decideArchive', () {
    ({ArchiveAction action, int through})? decide(
      Map<int, EpisodeMark> eps, {
      ShowMark? mark,
      AiringEpisode? last,
      AiringEpisode? next,
    }) =>
        decideArchive(
            mark: mark,
            episodes: eps,
            air: _air(last: last ?? _ep(2, 8), next: next));

    final finale = episodeOrdinal(2, 8);
    const archived =
        ShowMark(archived: true, cleared: false, through: 20008, at: 100);

    test('watching the last aired episode archives the show', () {
      expect(decide({finale: _seen(50)}),
          (action: ArchiveAction.archive, through: finale));
    });

    test('an unwatched finale does not', () {
      expect(decide({episodeOrdinal(2, 7): _seen(50)}), isNull);
    });

    test('caught up mid-season is not finished', () {
      expect(decide({finale: _seen(50)}, next: _ep(2, 9)), isNull);
    });

    test('a dated next season is a gap, so it is', () {
      expect(decide({finale: _seen(50)}, next: _ep(3, 1))?.action,
          ArchiveAction.archive);
    });

    test('part-way through an episode since the finale: still watching', () {
      final early = episodeOrdinal(1, 3);
      expect(decide({finale: _seen(50), early: _partWay(60)}), isNull);
      expect(decide({finale: _seen(50), early: _partWay(40)})?.action,
          ArchiveAction.archive);
    });

    test('watched past what TMDB lists: wrong show, leave it alone', () {
      expect(decide({finale: _seen(50), episodeOrdinal(3, 1): _seen(60)}),
          isNull);
    });

    test('a new episode brings an archived show back', () {
      expect(decide({finale: _seen(50)}, mark: archived, last: _ep(3, 1)),
          (action: ArchiveAction.giveBack, through: episodeOrdinal(3, 1)));
    });

    test('nothing new leaves it archived', () {
      expect(decide({finale: _seen(50)}, mark: archived), isNull);
    });

    test('archived unfinished: new episodes do not bring it back', () {
      expect(
          decide({episodeOrdinal(1, 1): _seen(50)},
              mark: const ShowMark(
                  archived: true, cleared: false, through: 0, at: 100),
              last: _ep(3, 1)),
          isNull);
    });

    test('taken out by hand stays out until something more is watched', () {
      const cleared =
          ShowMark(archived: false, cleared: true, through: 0, at: 100);
      expect(decide({finale: _seen(50)}, mark: cleared), isNull);
      expect(decide({finale: _seen(150)}, mark: cleared)?.action,
          ArchiveAction.archive);
    });

    test('back, then caught up mid-season: an ordinary airing show again', () {
      const returned =
          ShowMark(archived: false, cleared: false, through: 30001, at: 100);
      expect(
          decide({episodeOrdinal(3, 1): _seen(150)},
                  mark: returned, last: _ep(3, 1), next: _ep(3, 2))
              ?.action,
          ArchiveAction.clear);
    });
  });

  group('in the app', () {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;

    late Directory dir;
    late LibraryRepository repo;
    late ProviderContainer c;
    late _FakeTmdb tmdb;
    late Playlist playlist;

    const movie = StreamItem(
        playlistId: 1,
        kind: StreamKind.movie,
        name: 'EN - Arrival (2016)',
        url: 'http://x.invalid/m');
    const show = StreamItem(
        playlistId: 1,
        kind: StreamKind.series,
        name: 'Severance (2022)',
        url: '55');

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('lumen_archive');
      AppDatabase.resetForTest();
      final db = await AppDatabase.open(overridePath: '${dir.path}/lumen.db');
      repo = LibraryRepository(db);
      final id = await db.insertPlaylist(const Playlist(
          name: 'p', kind: SourceKind.m3u, url: 'http://x.invalid', createdAt: 1));
      await db.replaceStreams(id, [movie, show]);
      playlist = (await db.playlists()).single;
      tmdb = _FakeTmdb(repo, _air(last: _ep(1, 2)));
      final index = await TitleIndex.build(
          id, await repo.vodItemsStream(id).toList());
      c = ProviderContainer(overrides: [
        repositoryProvider.overrideWith((ref) => repo),
        activePlaylistProvider.overrideWith((ref) => playlist),
        titleIndexProvider.overrideWith((ref) => index),
        tmdbServiceProvider.overrideWith((ref) => tmdb),
      ]);
      // Listened to, as a page would: an unlistened provider whose dependency
      // moves mid-load is never re-run, so its future would hang.
      c.listen(favoritesByKindProvider(StreamKind.movie), (_, __) {});
      c.listen(favoritesByKindProvider(StreamKind.series), (_, __) {});
    });

    tearDown(() async {
      c.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      AppDatabase.resetForTest();
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    Future<List<String>> myList(StreamKind kind) async => [
          for (final i in await c.read(favoritesByKindProvider(kind).future))
            i.name
        ];
    Future<List<String>> continuing() async {
      c.invalidate(watchedIdsProvider);
      c.invalidate(continueWatchingProvider);
      return [
        for (final i in await c.read(continueWatchingProvider.future)) i.name
      ];
    }

    Future<void> watch(int s, int e) =>
        repo.db.saveEpisodeProgress(episodeKey('Severance', s, e), 95, 100);

    test('a watched movie leaves both lists, and adding it again wins',
        () async {
      await repo.toggleFavorite(movie, true);
      await repo.db.saveEpisodeProgress(
          movieProgressKey('Arrival'), 600000, 6000000);
      expect(await myList(StreamKind.movie), [movie.name]);
      expect(await continuing(), [movie.name]);

      await c.read(archiveServiceProvider).setMovieWatched(movie, true);
      expect(await myList(StreamKind.movie), isEmpty);
      expect(await continuing(), isEmpty);
      expect((await c.read(archivedItemsProvider.future)).single.name,
          movie.name);
      // The favourite itself is untouched, so un-watching restores the list.
      expect(await repo.favoriteKeys(), {'movie:arrival'});

      await repo.toggleFavorite(movie, true);
      c.invalidate(favoriteKeysProvider);
      expect(await myList(StreamKind.movie), [movie.name]);
    });

    test('un-watching clears the movie and its resume point', () async {
      await repo.db.saveEpisodeProgress(movieProgressKey('Arrival'), 95, 100);
      expect((await c.read(archiveProvider.future)).movies, isNotEmpty);
      await c.read(archiveServiceProvider).setMovieWatched(movie, false);
      expect((await c.read(archiveProvider.future)).movies, isEmpty);
      expect(await continuing(), isEmpty);
    });

    test('a finished show is archived, then returns with a new episode',
        () async {
      await repo.toggleFavorite(show, true);
      await watch(1, 1);
      await c.read(archiveServiceProvider).evaluate(show.name);
      expect(await continuing(), [show.name], reason: 'one episode left');

      await watch(1, 2);
      await c.read(archiveServiceProvider).evaluate(show.name);
      expect(await continuing(), isEmpty);
      expect(await myList(StreamKind.series), isEmpty);

      // Trakt can stamp old plays "now" when a page is opened; that is not a
      // reason for the show to resurface.
      await repo.db.markEpisodesWatchedFromTrakt([episodeKey('Severance', 1, 3)]);
      expect(await continuing(), isEmpty);

      // Long after the last play, so only the marker can bring it back.
      await repo.db.db.rawUpdate(
          "UPDATE episode_progress SET updated_at=1 WHERE ep_key LIKE '%|%'");
      tmdb.air = _air(last: _ep(2, 1), next: _ep(2, 2));
      await repo.setSetting('archive_checks', null);
      await c.read(archiveServiceProvider).sweep();
      expect(await continuing(), [show.name]);
      expect(await myList(StreamKind.series), [show.name]);
    });

    test('a failed check is not "nothing new" and is retried sooner', () async {
      await watch(1, 2);
      tmdb.air = null;
      await c.read(archiveServiceProvider).sweep();
      expect((await c.read(archiveProvider.future)).shows, isEmpty);
      final checks =
          jsonDecode((await repo.getSetting('archive_checks'))!) as Map;
      final wait = (checks['severance'] as int) -
          DateTime.now().millisecondsSinceEpoch;
      expect(wait, lessThan(const Duration(hours: 3).inMilliseconds));
    });

    test('the marker syncs under the namespace every server accepts', () async {
      await watch(1, 2);
      await c.read(archiveServiceProvider).archiveShow(show.name);
      final op = (await repo.db.db.query('sync_outbox',
              where: 'k=?', whereArgs: ['arc:show:severance']))
          .single;
      expect(op['ns'], 'prog');

      // And lands on another device through the ordinary pull.
      await repo.db.db.delete('episode_progress');
      c.invalidate(watchedIdsProvider);
      expect((await c.read(archiveProvider.future)).shows, isEmpty);
      await applyRemoteDocs(repo, [
        SyncDoc('prog', '${op['k']}', '${op['v']}', false,
            op['updated_at'] as int, 'other', 1)
      ]);
      c.invalidate(watchedIdsProvider);
      expect((await c.read(archiveProvider.future)).shows.keys,
          ['show:severance']);
    });

    test('opening a watched title for a moment does not un-watch it', () async {
      final key = movieProgressKey('Arrival');
      await repo.db.setEpisodesWatched([key], true);
      await repo.db.saveEpisodeProgress(key, 20000, 6000000);
      expect((await repo.db.episodeProgressAll())[key]!.watched, isTrue);
      await repo.db.saveEpisodeProgress(key, 90000, 6000000);
      expect((await repo.db.episodeProgressAll())[key]!.watched, isFalse);
    });

    test('old Trakt history cannot undo an un-watch; a newer play can',
        () async {
      final key = movieProgressKey('Arrival');
      await repo.db.setEpisodesWatched([key], true);
      await repo.db.setEpisodesWatched([key], false);
      expect(await repo.db.applyTraktWatched({key: 1000}), isFalse);
      expect(await repo.db.applyTraktWatched({key: 0}), isFalse);
      final later = DateTime.now().millisecondsSinceEpoch + 60000;
      expect(await repo.db.applyTraktWatched({key: later}), isTrue);
      expect((await repo.db.archiveRows()).single.updatedAt, later);
    });

    test('marking then un-marking offline queues only the last word', () async {
      await repo.setSetting('trakt_access_token', 'T');
      await repo.setSetting('trakt_refresh_token', 'R');
      final svc = TraktService(repo);
      // Tests have no network, so every attempt queues.
      await svc.setMovieWatched('Arrival', watched: true);
      await svc.setMovieWatched('Arrival', watched: false);
      final ops = [
        for (final r in await repo.db.outboxAll())
          (jsonDecode(r.payload) as Map)['op']
      ];
      expect(ops, ['history_remove']);
    });

    Future<(TraktService, _Trakt)> trakt(
        List<({String title, int year, int id})> history) async {
      await repo.setSetting('trakt_access_token', 'T');
      await repo.setSetting('trakt_refresh_token', 'R');
      final http = _Trakt(history);
      return (TraktService(repo)..debugHttpAdapter = http, http);
    }

    const dunes = [
      (title: 'Dune', year: 1984, id: 1),
      (title: 'Dune', year: 2021, id: 2),
    ];

    test('un-watching removes that film from Trakt, never a namesake',
        () async {
      final (svc, http) = await trakt(dunes);
      await svc.setMovieWatched('Dune', year: 2021, watched: false);
      expect(http.removed, [2]);
      // No year to go on: leave both rather than guess.
      await svc.setMovieWatched('Dune', watched: false);
      expect(http.removed, [2]);
      // Not in the history at all, though search would offer something.
      await svc.setMovieWatched('Arrival', watched: false);
      expect(http.removed, [2]);
      expect(await repo.db.outboxAll(), isEmpty);
    });

    for (final (year, leaves) in [(1996, false), (2016, true)]) {
      test('Trakt history of a $year film ${leaves ? 'archives' : 'spares'} '
          'the 2016 one', () async {
        final (svc, _) = await trakt([(title: 'Arrival', year: year, id: 5)]);
        final index = await TitleIndex.build(playlist.id!,
            await repo.vodItemsStream(playlist.id!).toList());
        final c2 = ProviderContainer(overrides: [
          repositoryProvider.overrideWith((ref) => repo),
          activePlaylistProvider.overrideWith((ref) => playlist),
          titleIndexProvider.overrideWith((ref) => index),
          traktServiceProvider.overrideWith((ref) => svc),
        ]);
        addTearDown(c2.dispose);
        c2.listen(watchedIdsProvider, (_, __) {});
        // The reconcile runs behind the first read and stamps this when done.
        for (var i = 0; i < 100; i++) {
          if (await repo.getSetting('trakt_watched_sync_at') != null) break;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(await repo.getSetting('trakt_watched_sync_at'), isNotNull);
        expect(await repo.db.archiveRows(), leaves ? hasLength(1) : isEmpty);
      });
    }
  });
}
