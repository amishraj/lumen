import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/data/db/app_database.dart';
import 'package:lumen/data/sources/realdebrid_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Downloads: the quality tiers must pick the file the label promises, and the
/// v7 table must round-trip the lifecycle the manager depends on — and must
/// never hand back an absolute path, which is what made downloads vanish on
/// every iOS app update.
void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  RdStream s(String q, int? mb, {String label = 'x'}) => RdStream(
      url: 'http://x/$q/$mb',
      quality: q,
      label: label,
      size: mb == null ? null : '$mb MB',
      sizeMb: mb);

  group('pickForDownload', () {
    final catalog = [
      s('1080p', 11000), // near-remux
      s('1080p', 2400), // compact HD
      s('1080p', 800), // starved "1080p"
      s('720p', 1400),
      s('720p', 900),
      s('480p', 500),
    ];

    test('high takes the biggest 1080p inside the cap', () {
      final pick = RealDebridService.pickForDownload(
          catalog, DownloadQuality.high);
      expect(pick!.quality, '1080p');
      expect(pick.sizeMb, 11000);
    });

    test('high never picks past the cap', () {
      final pick = RealDebridService.pickForDownload(
          [s('1080p', 40000), s('1080p', 2400)], DownloadQuality.high);
      expect(pick!.sizeMb, 2400, reason: 'a 40 GB remux is not a download');
    });

    test('medium is the streaming smart pick', () {
      final pick = RealDebridService.pickForDownload(
          catalog, DownloadQuality.medium);
      expect(pick!.quality, '1080p');
      expect(pick.sizeMb, 2400);
    });

    test('low prefers a small 720p over any 1080p', () {
      final pick =
          RealDebridService.pickForDownload(catalog, DownloadQuality.low);
      expect(pick!.quality, '720p');
      expect(pick.sizeMb, 900);
    });

    test('low still enforces a floor — no 100 MB mush', () {
      final pick = RealDebridService.pickForDownload(
          [s('720p', 80), s('720p', 700)], DownloadQuality.low,
          isEpisode: false);
      expect(pick!.sizeMb, 700);
    });

    test('episodes use episode-sized bands', () {
      final pick = RealDebridService.pickForDownload(
          [s('720p', 350), s('720p', 2200)], DownloadQuality.low,
          isEpisode: true);
      expect(pick!.sizeMb, 350);
    });

    test('empty in, null out', () {
      expect(
          RealDebridService.pickForDownload(const [], DownloadQuality.high),
          isNull);
    });
  });

  group('downloads table', () {
    late Directory dir;
    late AppDatabase app;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('lumen_dl_test');
      AppDatabase.resetForTest();
      app = await AppDatabase.open(overridePath: '${dir.path}/lumen.db');
    });

    tearDown(() async {
      AppDatabase.resetForTest();
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    test('lifecycle: enqueue → progress → done, keyed like watch state',
        () async {
      await app.downloadUpsert(
        key: 'movie:heat',
        title: 'Heat',
        kind: 'movie',
        url: 'http://x/heat.mkv',
        file: 'movie_heat.mkv',
        status: 'queued',
        quality: '1080p · Medium',
      );
      await app.downloadProgress('movie:heat',
          receivedBytes: 500, totalBytes: 1000);
      var row = await app.downloadByKey('movie:heat');
      expect(row!['received_bytes'], 500);
      expect(row['total_bytes'], 1000);

      await app.downloadStatus('movie:heat', 'done');
      row = await app.downloadByKey('movie:heat');
      expect(row!['status'], 'done');
      expect(await app.downloadsBytes(), 500);
    });

    test('re-enqueueing the same key replaces, never duplicates', () async {
      for (var i = 0; i < 2; i++) {
        await app.downloadUpsert(
          key: 'breakingbad|s1e1',
          title: 'S1 E1 · Pilot',
          showTitle: 'Breaking Bad',
          kind: 'episode',
          season: 1,
          episode: 1,
          url: 'http://x/$i',
          file: 'breakingbad_s1e1.mkv',
          status: 'queued',
        );
      }
      final all = await app.downloadsAll();
      expect(all.length, 1);
      expect(all.first['url'], 'http://x/1');
      // The replace resets progress — a restarted download starts over.
      expect(all.first['received_bytes'], 0);
    });

    test('v7 columns exist and the offline metadata round-trips', () async {
      await app.downloadUpsert(
        key: 'severance|s1e4',
        title: 'S1 E4 · The You You Are',
        showTitle: 'Severance',
        kind: 'episode',
        season: 1,
        episode: 4,
        url: 'http://x/e4.mkv',
        file: 'severance_s1e4.mkv',
        status: 'queued',
        showKey: 'severance',
        episodeTitle: 'The You You Are',
        year: '2022',
        posterUrl: 'http://img/severance.jpg',
        overview: 'Mark leads his team.',
        runtimeSecs: 2400,
      );
      var row = (await app.downloadByKey('severance|s1e4'))!;
      expect(row['file'], 'severance_s1e4.mkv');
      expect(row['show_key'], 'severance');
      expect(row['episode_title'], 'The You You Are');
      expect(row['year'], '2022');
      expect(row['poster_url'], 'http://img/severance.jpg');
      expect(row['runtime_secs'], 2400);
      // Nothing container-scoped is ever persisted — that is the whole point
      // of v7. `path` mirrors `file` for diagnostics only.
      expect('${row['path']}'.contains('/'), isFalse);

      // Artwork lands after the row, once the poster has been fetched.
      expect(row['poster'], isNull);
      await app.downloadPoster('severance|s1e4', 'severance_s1e4.jpg');
      row = (await app.downloadByKey('severance|s1e4'))!;
      expect(row['poster'], 'severance_s1e4.jpg');
    });

    test('delete removes the row and the byte count', () async {
      await app.downloadUpsert(
          key: 'movie:x',
          title: 'X',
          kind: 'movie',
          url: 'u',
          file: 'movie_x.mkv',
          status: 'queued');
      await app.downloadProgress('movie:x', receivedBytes: 42);
      await app.downloadDelete('movie:x');
      expect(await app.downloadByKey('movie:x'), isNull);
      expect(await app.downloadsBytes(), 0);
    });
  });
}
