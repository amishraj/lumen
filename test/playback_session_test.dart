import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/aurora/player/playback_session.dart';
import 'package:lumen/data/db/app_database.dart';
import 'package:lumen/data/models/models.dart';
import 'package:lumen/data/repositories/library_repository.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Coming back to what was playing after the box killed the app.
///
/// The scenario: pause an episode on a Google TV, walk away, the screensaver
/// starts, Android reclaims the app. Nothing in Flutter survives that, so the
/// next launch landed on Home and rebuilt the world while the episode you were
/// on was simply gone.
///
/// The record is written at every checkpoint and DELETED in the player's
/// dispose — which is the whole trick, since dispose runs on a deliberate exit
/// and never on a kill. So "a record is still here" means "that session was
/// interrupted", and that is the only signal the restore needs.
void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late LibraryRepository repo;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('lumen_session');
    AppDatabase.resetForTest();
    repo = LibraryRepository(
        await AppDatabase.open(overridePath: '${dir.path}/lumen.db'));
  });

  tearDown(() async {
    AppDatabase.resetForTest();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  List<StreamItem> season(int n) => [
        for (var i = 1; i <= n; i++)
          StreamItem(
            playlistId: 1,
            kind: StreamKind.series,
            name: 'S02E$i',
            url: 'http://example.invalid/e$i',
            logo: 'http://example.invalid/e$i.jpg',
          )
      ];

  PlaybackSession sessionAt(int index,
          {int n = 8, int savedAt = 1, int positionMs = 900000}) =>
      PlaybackSession(
        queue: season(n),
        index: index,
        positionMs: positionMs,
        durationMs: 1800000,
        savedAt: savedAt,
        title: 'The Show',
        isShow: true,
        episodes: [for (var i = 1; i <= n; i++) (2, i)],
        overviews: [for (var i = 1; i <= n; i++) 'ep $i'],
        iptvUrl: 'http://example.invalid/iptv',
        urls: {index: 'http://debrid.invalid/resolved'},
      );

  test('a session round-trips through the database', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await savePlaybackSession(repo, sessionAt(4, savedAt: now));

    final back = await readPlaybackSession(repo);
    expect(back, isNotNull);
    expect(back!.index, 4);
    expect(back.item!.name, 'S02E5');
    expect(back.queue, hasLength(8));
    expect(back.title, 'The Show');
    expect(back.isShow, isTrue);
    expect(back.episodes![4], (2, 5));
    expect(back.overviews![4], 'ep 5');
    expect(back.iptvUrl, 'http://example.invalid/iptv');
    expect(back.urls[4], 'http://debrid.invalid/resolved');
    expect(back.fraction, closeTo(0.5, 0.001));
  });

  test('clearing it is what a deliberate exit leaves behind', () async {
    await savePlaybackSession(
        repo, sessionAt(0, savedAt: DateTime.now().millisecondsSinceEpoch));
    expect(await readPlaybackSession(repo), isNotNull);

    await clearPlaybackSession(repo);
    expect(await readPlaybackSession(repo), isNull,
        reason: 'backing out of the player must not reopen it next launch');
  });

  test('a stale session is dropped rather than reopened', () async {
    final old = DateTime.now()
        .subtract(const Duration(hours: 20))
        .millisecondsSinceEpoch;
    await savePlaybackSession(repo, sessionAt(2, savedAt: old));

    expect(await readPlaybackSession(repo), isNull);
    // ...and it is not left lying around to be re-evaluated forever.
    expect(await repo.getSetting('player:session'), anyOf(isNull, isEmpty));
  });

  test('corrupt or empty records read as nothing to restore', () async {
    await repo.setSetting('player:session', 'not json at all');
    expect(await readPlaybackSession(repo), isNull);

    await repo.setSetting('player:session', '{"queue":[]}');
    expect(await readPlaybackSession(repo), isNull);
  });

  test('an enormous queue keeps the episode, not the season', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await savePlaybackSession(repo, sessionAt(300, n: 900, savedAt: now));

    final back = await readPlaybackSession(repo);
    expect(back, isNotNull);
    expect(back!.queue, hasLength(1),
        reason: 'a 900-entry queue is not worth re-encoding every checkpoint');
    expect(back.index, 0);
    expect(back.item!.name, 'S02E301', reason: 'still the right episode');
    expect(back.urls[0], 'http://debrid.invalid/resolved');
    expect(back.fraction, closeTo(0.5, 0.001));
  });

  test('a per-index list that no longer lines up is discarded', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await repo.setSetting(
        'player:session',
        '{"queue":[{"name":"S02E1","url":"u","kind":"series","playlist_id":1}],'
            '"index":0,"position_ms":1,"duration_ms":2,"saved_at":$now,'
            '"episodes":[[2,1],[2,2],[2,3]],"overviews":["a","b","c"]}');

    final back = await readPlaybackSession(repo);
    expect(back, isNotNull);
    expect(back!.episodes, isNull,
        reason: 'a misaligned map would scrobble the wrong episode');
    expect(back.overviews, isNull);
  });

  test('the record is device-local — never an account setting', () async {
    await savePlaybackSession(
        repo, sessionAt(1, savedAt: DateTime.now().millisecondsSinceEpoch));
    final journaled = await repo.db.db.query('sync_outbox');
    expect(journaled.where((r) => '${r['k']}'.contains('player:session')),
        isEmpty,
        reason: 'the TV must not reopen its player on the phone');
  });
}
