import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/aurora/widgets/aurora_cards.dart';
import 'package:lumen/aurora/widgets/aurora_image.dart';
import 'package:lumen/data/db/app_database.dart';
import 'package:lumen/data/models/models.dart';
import 'package:lumen/data/repositories/library_repository.dart';
import 'package:lumen/data/sources/tmdb_service.dart';
import 'package:lumen/data/sources/trakt_service.dart';
import 'package:lumen/data/title_index.dart';
import 'package:lumen/state/downloads.dart';
import 'package:lumen/state/providers.dart';
import 'package:lumen/state/title_art.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Continue Watching drew only the IPTV library's own logo, so a show the
/// library doesn't carry had no thumbnail while its title page — which asks
/// TMDB — had one. These pin the card to the title page's artwork, and the
/// metadata cache underneath to the device.
void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('metadata cache', () {
    late Directory dir;
    late AppDatabase db;
    late LibraryRepository repo;
    late HttpServer server;
    var status = 200;
    var known = true;
    final hits = <String>[];

    setUp(() async {
      HttpOverrides.global = null; // the test binding blocks real sockets
      status = 200;
      known = true;
      hits.clear();
      dir = await Directory.systemTemp.createTemp('lumen_art');
      AppDatabase.resetForTest();
      db = await AppDatabase.open(overridePath: '${dir.path}/lumen.db');
      repo = LibraryRepository(db);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((r) {
        hits.add(r.uri.path);
        final Object body = r.uri.path.contains('/search/')
            ? {
                'results': known
                    ? [
                        {'id': 1}
                      ]
                    : []
              }
            : r.uri.path.contains('/popular')
                ? {
                    'results': [
                      {'id': 1, 'name': 'Severance'}
                    ]
                  }
                : {
                    'id': 1,
                    'name': 'Severance',
                    'backdrop_path': '/b.jpg',
                    'seasons': [
                      {'season_number': 1, 'episode_count': 9},
                      {'season_number': 2, 'episode_count': 10},
                    ],
                  };
        r.response
          ..statusCode = status
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(status == 200 ? body : {'status_code': 25}))
          ..close();
      });
      // Signed in to a Lumen account with no TMDB key of its own.
      await repo.setSetting('lumen_token', 't');
      await repo.setSetting(
          'lumen_api_base', 'http://127.0.0.1:${server.port}');
    });
    tearDown(() async {
      await server.close(force: true);
      await db.db.close();
      AppDatabase.resetForTest();
      await dir.delete(recursive: true);
    });

    Future<TmdbInfo?> look() =>
        TmdbService(repo).lookup('Severance', isShow: true);

    test('one fetch per title, shared by simultaneous askers and restarts',
        () async {
      final svc = TmdbService(repo);
      final both = await Future.wait([
        svc.lookup('Severance', isShow: true),
        svc.lookup('Severance', isShow: true),
      ]);
      expect(both.map((i) => i?.backdrop), everyElement(endsWith('/b.jpg')));
      expect((await look())?.backdrop, endsWith('/b.jpg'));
      expect(hits, hasLength(2)); // one search + one detail
    });

    test('a refused request is not remembered as "no such title"', () async {
      status = 429;
      expect(await look(), isNull);
      status = 200;
      expect((await look())?.backdrop, isNotNull);
    });

    test('a real miss is remembered, a pre-2.4.1 one is asked again', () async {
      known = false;
      expect(await look(), isNull);
      final n = hits.length;
      expect(await look(), isNull);
      expect(hits, hasLength(n));

      known = true;
      await repo.setSetting('tmdb:detail:tv:severance|', '0');
      expect((await look())?.backdrop, isNotNull);
    });

    test('a show that gained episodes is noticed, then left alone', () async {
      const key = 'tmdb:detail:tv:severance|';
      final svc = TmdbService(repo);
      await repo.setSetting(
          key,
          jsonEncode({
            'id': 1,
            'seasons': [
              {'season_number': 1, 'episode_count': 9}
            ]
          }));
      await repo.setSetting('tmdb:season:1:1', 'kept');
      await repo.setSetting('tmdb:season:1:2', 'short');

      status = 429;
      expect(await svc.refreshShow('Severance'), isFalse);
      expect((await look())?.seasonNumbers, [1]); // saved copy survives

      status = 200;
      expect(await svc.refreshShow('Severance'), isTrue);
      expect((await look())?.seasonNumbers, [1, 2]);
      expect(await repo.getSetting('tmdb:season:1:1'), 'kept');
      expect(await repo.getSetting('tmdb:season:1:2'), isNull);

      final n = hits.length;
      expect(await svc.refreshShow('Severance'), isFalse); // fresh: no request
      expect(hits, hasLength(n));

      Future<void> age(String showStatus) async => repo.setSetting(
          key,
          jsonEncode({
            ...jsonDecode((await repo.getSetting(key))!) as Map,
            'status': showStatus,
            '_at': DateTime.now()
                .subtract(const Duration(days: 1))
                .millisecondsSinceEpoch,
          }));
      await age('Ended');
      await svc.refreshShow('Severance');
      expect(hits, hasLength(n)); // a day is nothing for a finished show
      await age('Returning Series');
      await svc.refreshShow('Severance');
      expect(hits, hasLength(n + 1));
    });

    test('an expired list is still served when the network is down', () async {
      final svc = TmdbService(repo);
      expect(await svc.popular(show: true), hasLength(1));
      final row = jsonDecode((await repo.getSetting('tmdb:popular:tv'))!)
          as Map<String, dynamic>;
      await repo.setSetting('tmdb:popular:tv', jsonEncode({...row, 'at': 0}));
      status = 429;
      expect(await svc.popular(show: true), hasLength(1));
    });

    test('an expired air date is "unknown", not still true', () async {
      final svc = TmdbService(repo);
      await svc.lookup('Severance', isShow: true);
      expect(await svc.airStatus('Severance'), isNotNull);
      final row = jsonDecode((await repo.getSetting('tmdb:air:1'))!) as Map;
      await repo.setSetting('tmdb:air:1', jsonEncode({...row, 'at': 0}));
      status = 429;
      expect(await svc.airStatus('Severance'), isNull);
    });

    test('Continue Watching keeps library art while the index is building',
        () async {
      const pl = Playlist(
          id: 1,
          name: 'p',
          kind: SourceKind.m3u,
          url: 'http://example.invalid',
          createdAt: 0);
      await repo.db.saveEpisodeProgress(
          episodeKey('Severance', 1, 1), 600000, 3000000);
      final index = await TitleIndex.build(1, const [
        StreamItem(
            id: 9,
            playlistId: 1,
            kind: StreamKind.series,
            name: 'EN - Severance (2022)',
            logo: 'http://example.invalid/s.jpg',
            url: 'x'),
      ]);

      Future<StreamItem> open(TitleIndex? idx) async {
        final c = ProviderContainer(overrides: [
          repositoryProvider.overrideWith((_) => repo),
          activePlaylistProvider.overrideWith((_) => pl),
          titleIndexProvider.overrideWith((_) => idx),
          traktConnectedProvider.overrideWith((_) => false),
        ]);
        addTearDown(c.dispose);
        await c.read(titleIndexProvider.future);
        return (await c.read(continueWatchingProvider.future)).single;
      }

      expect((await open(null)).logo, isNull);
      expect((await open(index)).logo, endsWith('s.jpg'));
      expect((await open(null)).logo, endsWith('s.jpg'));
    });
  });

  testWidgets('a card with no logo, or a dead one, draws the title page artwork',
      (tester) async {
    // Nothing listens on port 1, so any logo here is a dead link.
    HttpOverrides.global = null;
    final dir = Directory.systemTemp.createTempSync('lumen_card');
    addTearDown(() => dir.deleteSync(recursive: true));
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) async => dir.path);
    final asked = <String>[];
    StreamItem show(String name, String? logo) => StreamItem(
        playlistId: 1,
        kind: StreamKind.series,
        name: name,
        logo: logo,
        url: '');
    await tester.pumpWidget(ProviderScope(
      overrides: [
        progressFractionsProvider.overrideWith((_) => {}),
        watchedIdsProvider.overrideWith((_) => {}),
        downloadedTitleKeysProvider.overrideWithValue(const {}),
        titleArtProvider.overrideWith((ref, args) {
          asked.add(args.title);
          return 'http://127.0.0.1:1/tmdb.jpg';
        }),
      ],
      child: MaterialApp(
        home: Row(children: [
          AuroraWideCard(
              item: show('Severance', null), width: 200, onTap: () {}),
          AuroraWideCard(
              item: show('Silo', 'http://127.0.0.1:1/own.jpg'),
              width: 200,
              onTap: () {}),
        ]),
      ),
    ));
    await tester.pump();
    final urls = tester
        .widgetList<AuroraImage>(find.byType(AuroraImage))
        .map((i) => i.url);
    expect(urls, contains('http://127.0.0.1:1/tmdb.jpg'));
    expect(asked, ['Severance']); // Silo has a logo: nothing to ask yet

    for (var i = 0; i < 50 && asked.length < 2; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    expect(asked, ['Severance', 'Silo']); // …until that logo fails
    await tester.pumpWidget(const SizedBox());
    // Let the image cache's delayed clean-up run out inside the fake clock.
    for (var i = 0; i < 8; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)));
      await tester.pump(const Duration(seconds: 11));
    }
  });
}
