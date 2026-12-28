import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/aurora/aurora_theme.dart';
import 'package:lumen/aurora/screens/aurora_upcoming.dart';
import 'package:lumen/aurora/widgets/aurora_shelf.dart';
import 'package:lumen/aurora/widgets/aurora_upcoming_card.dart';
import 'package:lumen/data/db/app_database.dart';
import 'package:lumen/data/repositories/library_repository.dart';
import 'package:lumen/data/sources/tmdb_service.dart';
import 'package:lumen/data/sources/trakt_service.dart';
import 'package:lumen/state/connectivity.dart';
import 'package:lumen/state/providers.dart';
import 'package:lumen/state/upcoming.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Upcoming episodes: whose shows are followed, what counts as upcoming, and
/// how a schedule is kept current without re-asking about everything.
void main() {
  // Monday.
  final today = DateTime(2026, 12, 28, 21, 30);
  final nowMs = today.millisecondsSinceEpoch;

  ScheduledEpisode ep(int s, int e, String date, [String? name]) =>
      ScheduledEpisode(
          season: s, episode: e, date: parseAirDate(date)!, name: name);

  TrackedShow show(String t, {bool favorite = false, bool archived = false}) =>
      TrackedShow(
          key: 'show:${t.toLowerCase()}',
          title: t,
          favorite: favorite,
          archived: archived);

  ShowSchedule sched(String t, List<ScheduledEpisode> eps,
          {int? undated, bool ended = false, int? at}) =>
      ShowSchedule(
          title: t,
          episodes: eps,
          undatedSeason: undated,
          ended: ended,
          checkedAt: at ?? nowMs);

  ({double fraction, bool watched, int updatedAt}) prog(
          {double f = 0, bool w = false, int at = 0}) =>
      (fraction: f, watched: w, updatedAt: at);

  group('tracked shows', () {
    test('watched, saved, archived and Trakt shows merge into one entry each',
        () {
      final shows = buildTrackedShows(
        favoriteKeys: {'show:severance', 'movie:heat', 'live:url:x'},
        progress: {
          'severance|s1e1': prog(w: true, at: 5),
          'severance|s1e2': prog(f: .4, at: 6),
          'dark|s1e1': prog(f: .5, at: 9),
          'show:lost': prog(w: true),
          'movie:heat': prog(w: true),
          'arc:show:lost': prog(w: true),
        },
        archivedKeys: {'show:lost', 'show:fargo'},
        watchlist: const [
          TraktItem(title: 'Severance', year: 2022, type: 'show'),
          TraktItem(title: 'Dune', year: 2021, type: 'movie'),
        ],
        watchedShows: const [TraktItem(title: 'Silo', year: 2023, type: 'show')],
      );
      expect({for (final s in shows) s.key}, {
        'show:severance',
        'show:dark',
        'show:lost',
        'show:fargo',
        'show:silo',
      });
      expect(shows.length, 5);
      expect(shows.first.key, 'show:severance',
          reason: 'My List shows are refreshed first');
      expect(shows.first.title, 'Severance (2022)',
          reason: 'the year is what tells remakes apart');
      expect(shows.singleWhere((s) => s.key == 'show:lost').archived, isTrue);
    });

    test('a stream opened and closed straight away is not a followed show', () {
      expect(
          buildTrackedShows(
              favoriteKeys: {},
              progress: {'dark|s1e1': prog(f: .01)},
              archivedKeys: {}),
          isEmpty);
    });
  });

  group('schedule', () {
    test('today counts even late in the evening, yesterday does not', () {
      final got = buildUpcoming([
        show('A')
      ], {
        'show:a': sched('A', [
          ep(1, 1, '2026-12-27'),
          ep(1, 2, '2026-12-28'),
          ep(1, 3, '2027-01-04'),
        ])
      }, today);
      expect([for (final e in got) e.episodeLabel], ['S1 E2', 'S1 E3']);
      expect(airDayLabel(got.first.date, today), 'Today');
    });

    test('a season dropping at once is one entry; undated seasons come last',
        () {
      final got = buildUpcoming([
        show('B'),
        show('A'),
      ], {
        'show:a': sched('A', [
          ep(5, 2, '2027-01-10', 'Two'),
          ep(5, 1, '2027-01-10', 'One'),
          ep(5, 3, '2027-01-17', 'Three'),
        ]),
        'show:b': sched('B', const [], undated: 3),
      }, today);
      expect([for (final e in got) e.episodeLabel],
          ['S5 E1–E2 · 2 episodes', 'S5 E3 · Three', 'Season 3']);
      expect(nextPerShow(got).single.title, 'A',
          reason: 'a rail shows one dated card per show');
    });

    test('the reminder is favorites within two weeks, archived ones included',
        () {
      final got = favoritesComingSoon(
          buildUpcoming([
            show('Near', favorite: true, archived: true),
            show('Far', favorite: true),
            show('Other'),
          ], {
            'show:near': sched('Near', [ep(1, 1, '2027-01-11')]),
            'show:far': sched('Far', [ep(1, 1, '2027-01-12')]),
            'show:other': sched('Other', [ep(1, 1, '2026-12-29')]),
          }, today),
          today);
      expect(got.single.title, 'Near');
    });

    test('labels', () {
      String day(String d) => airDayLabel(parseAirDate(d), today);
      expect(day('2026-12-29'), 'Tomorrow');
      expect(day('2027-01-03'), 'Sunday');
      expect(day('2027-01-04'), 'Jan 4');
      expect(day('2027-12-04'), 'Dec 4, 2027');
      String sec(String d) => airSectionLabel(parseAirDate(d), today);
      expect(sec('2027-01-03'), 'This week');
      expect(sec('2027-01-04'), 'January 2027');
      expect(
          airSectionLabel(parseAirDate('2026-12-28'), DateTime(2026, 12, 2)),
          'Later this month');
      expect(parseAirDate(''), isNull);
    });

    test('survives a round trip, and a corrupt cache reads as empty', () {
      final back = decodeSchedules(encodeSchedules({
        'show:a': sched('A', [ep(1, 2, '2027-01-04', 'N')], undated: 2)
      }))['show:a']!;
      expect(back.episodes.single.date, DateTime(2027, 1, 4));
      expect(back.episodes.single.name, 'N');
      expect(back.undatedSeason, 2);
      expect(decodeSchedules('{"show:a":{'), isEmpty);
    });

    test('ended shows are re-checked far less often than airing ones', () {
      final dayAgo = nowMs - const Duration(hours: 25).inMilliseconds;
      expect(sched('A', const [], at: dayAgo).isDue(nowMs), isTrue);
      expect(sched('A', const [], ended: true, at: dayAgo).isDue(nowMs),
          isFalse);
    });

    test('opening keeps the key that watched marks are stored under', () {
      const s = TrackedShow(key: 'show:daredevil', title: 'Daredevil (2015)');
      const other = UpcomingEntry(
          show: s, title: "Marvel's Daredevil", season: 1);
      expect(other.toItem(1).name, 'Daredevil (2015)');
      const same = UpcomingEntry(show: s, title: 'Daredevil', season: 1);
      expect(same.toItem(1).name, 'Daredevil');
    });
  });

  group('from TMDB', () {
    Map<String, dynamic> tv(
            {Object? last, Object? next, List<Object> seasons = const []}) =>
        {
          'id': 9,
          'name': 'The Show',
          'status': 'Returning Series',
          'last_episode_to_air': last,
          'next_episode_to_air': next,
          'seasons': seasons,
        };
    Map<String, Object?> e(int s, int n, String d) => {
          'season_number': s,
          'episode_number': n,
          'air_date': d,
          'name': 'Name $n',
        };

    test("today's episode, the next one, the rest of the season and beyond",
        () {
      final got = scheduleFrom(
          ShowAirStatus.fromJson(tv(
            last: e(2, 3, '2026-12-28'),
            next: e(2, 4, '2027-01-04'),
            seasons: [
              {'season_number': 0, 'air_date': null},
              {'season_number': 2, 'air_date': '2026-12-14'},
              {'season_number': 3, 'air_date': null},
            ],
          )),
          const [
            TmdbEpisode(number: 2, name: 'Old', airDate: '2026-12-21'),
            TmdbEpisode(number: 4, name: 'Four', airDate: '2027-01-04'),
            TmdbEpisode(number: 5, name: 'Five', airDate: '2027-01-11'),
            TmdbEpisode(number: 6, name: 'Six'),
          ],
          today);
      expect([for (final x in got.episodes) x.episode], [3, 4, 5]);
      expect(got.undatedSeason, 3);
    });

    test('a dated new season stands in for its premiere', () {
      final got = scheduleFrom(
          ShowAirStatus.fromJson(tv(last: e(1, 8, '2025-01-01'), seasons: [
            {'season_number': 2, 'air_date': '2027-03-01'},
          ])),
          const [],
          today);
      expect(got.episodes.single.season, 2);
      expect(got.episodes.single.date, DateTime(2027, 3, 1));
      expect(got.undatedSeason, isNull);
    });

    test('nothing announced is an empty schedule, not a missing one', () {
      final got = scheduleFrom(
          ShowAirStatus.fromJson(tv(last: e(1, 8, '2025-01-01'))),
          const [],
          today);
      expect(got.episodes, isEmpty);
      expect(got.undatedSeason, isNull);
    });
  });

  group('refresh', () {
    late Directory dir;
    late LibraryRepository repo;

    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('lumen_upcoming');
      AppDatabase.resetForTest();
      repo = LibraryRepository(
          await AppDatabase.open(overridePath: '${dir.path}/lumen.db'));
    });
    tearDown(() async {
      AppDatabase.resetForTest();
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    test('asks only about due shows, and a failed check keeps what we knew',
        () async {
      final old = nowMs - const Duration(days: 2).inMilliseconds;
      await repo.setSetting(
          kUpcomingCacheKey,
          encodeSchedules({
            'show:fresh': sched('Fresh', [ep(1, 1, '2027-01-02')]),
            'show:broken': sched('Broken', [ep(1, 1, '2027-01-03')], at: old),
          }));
      final asked = <String>[];
      final c = ProviderContainer(overrides: [
        repositoryProvider.overrideWith((ref) async => repo),
        isOnlineProvider.overrideWith((ref) => _Online()),
        upcomingClockProvider.overrideWithValue(() => today),
        trackedShowsProvider.overrideWith(
            (ref) async => [show('Fresh'), show('Broken'), show('New')]),
        scheduleFetcherProvider.overrideWith((ref) async => (s) async {
              asked.add(s.title);
              return s.title == 'New'
                  ? sched('New', [ep(2, 1, '2027-01-01')])
                  : null;
            }),
      ]);
      addTearDown(c.dispose);
      c.listen(upcomingProvider, (_, __) {});

      final first = await c.read(upcomingProvider.future);
      expect([for (final e in first) e.title], ['Fresh', 'Broken'],
          reason: 'paints from the snapshot before any request');

      await Future<void>.delayed(const Duration(milliseconds: 2600));
      expect(asked..sort(), ['Broken', 'New']);
      expect([for (final e in c.read(upcomingProvider).value!) e.title],
          ['New', 'Fresh', 'Broken']);
      final stored =
          decodeSchedules(await repo.getSetting(kUpcomingCacheKey));
      expect(stored.keys, containsAll(['show:new', 'show:broken']));
      expect(stored['show:broken']!.checkedAt, old,
          reason: 'a failed check is not a successful empty one');
    });
  });

  testWidgets('a rail card fits the height the rail gives it', (tester) async {
    final entries = buildUpcoming([show('Severance')], {
      'show:severance': sched('Severance', [ep(3, 1, '2026-12-28', 'Hello')]),
    }, today);
    for (final width in const [196.0, 300.0]) {
      await tester.pumpWidget(ProviderScope(
        overrides: [upcomingClockProvider.overrideWithValue(() => today)],
        child: MaterialApp(
          theme: Aurora.theme(),
          home: Scaffold(
            body: AuroraShelf<UpcomingEntry>(
              title: 'Upcoming Episodes',
              items: entries,
              rowHeight: AuroraUpcomingCard.rowHeight(width),
              itemBuilder: (_, e, __) =>
                  AuroraUpcomingCard(entry: e, width: width),
            ),
          ),
        ),
      ));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('S3 E1 · Hello'), findsOneWidget);
    }
  });

  testWidgets('the page groups by day and labels archived shows',
      (tester) async {
    final entries = buildUpcoming([
      show('Severance', favorite: true),
      show('Lost', archived: true),
      show('Silo'),
    ], {
      'show:severance': sched('Severance', [ep(3, 1, '2026-12-28', 'Hello')]),
      'show:lost': sched('Lost', [ep(7, 1, '2026-12-31')]),
      'show:silo': sched('Silo', const [], undated: 4),
    }, today);
    for (final size in const [Size(390, 844), Size(1280, 720)]) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ProviderScope(
        key: ValueKey(size),
        overrides: [
          upcomingClockProvider.overrideWithValue(() => today),
          upcomingProvider.overrideWith(() => _Fixed(entries)),
        ],
        child: const MaterialApp(home: AuroraUpcomingScreen()),
      ));
      await tester.pumpAndSettle();
      expect(find.text('Today'), findsNWidgets(2)); // heading + chip
      expect(find.text('S3 E1 · Hello'), findsOneWidget);
      expect(find.text('This week'), findsOneWidget);
      expect(find.text('Thursday'), findsOneWidget);
      expect(find.text('Archived'), findsOneWidget);
      expect(find.text('Date not announced'), findsOneWidget);
      expect(find.text('Season 4'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });
}

/// No DNS probe: the test's own network is not what is being tested.
class _Online extends NetworkStatus {
  @override
  Future<bool> refresh() async => true;
}

class _Fixed extends UpcomingNotifier {
  _Fixed(this.entries);
  final List<UpcomingEntry> entries;
  @override
  Future<List<UpcomingEntry>> build() async => entries;
}
