import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/data/db/app_database.dart';
import 'package:lumen/data/repositories/library_repository.dart';
import 'package:lumen/data/sources/trakt_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Watching a download offline must still reach Trakt.
///
/// The hole this closes: a `stop` scrobble that could not be sent only ever
/// queued itself when the play was WATCHED (>=80%). Everything short of that —
/// the eleven episodes you got through on a flight, each closed halfway —
/// was attempted once against a dead network and then dropped on the floor.
/// Local progress survived, so the phone looked right; every other device
/// still offered episode one.
///
/// So a part-watched stop now queues a resume checkpoint, and the queue is
/// replayed as a pause scrobble. The two rules that keep a replay honest are
/// pinned here too: only the newest checkpoint per episode is kept, and a
/// checkpoint is dropped if Trakt has moved past it in the meantime.
class _Offline implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    throw DioException.connectionError(
        requestOptions: options, reason: 'no network');
  }

  @override
  void close({bool force = false}) {}
}

class _Online implements HttpClientAdapter {
  _Online({this.playback = const []});

  /// What `/sync/playback` reports — the "another device watched past this"
  /// case is expressed here.
  final List<Object> playback;

  final posts = <({String path, Map<String, dynamic> body})>[];
  final gets = <String>[];

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    if (options.method == 'GET') {
      gets.add(options.path);
      if (options.path.contains('/sync/playback')) {
        return _json(playback, 200);
      }
      if (options.path.contains('/search/')) {
        final type = options.path.contains('/search/show') ? 'show' : 'movie';
        return _json([
          {
            'type': type,
            type: {
              'title': '${options.queryParameters['query']}',
              'ids': {'trakt': 7, 'slug': 'the-show'},
            },
          }
        ], 200);
      }
      return _json(const [], 200);
    }
    posts.add((
      path: options.path,
      body: jsonDecode('${options.data}') as Map<String, dynamic>,
    ));
    return _json(const {}, 201);
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody _json(Object body, int status) => ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType]
      },
    );

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late LibraryRepository repo;
  late TraktService svc;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('lumen_trakt_offline');
    AppDatabase.resetForTest();
    final db = await AppDatabase.open(overridePath: '${dir.path}/lumen.db');
    repo = LibraryRepository(db);
    svc = TraktService(repo);
    await repo.setSetting('trakt_access_token', 'TOKEN');
    await repo.setSetting('trakt_refresh_token', 'R0');
  });

  tearDown(() async {
    AppDatabase.resetForTest();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  Future<List<Map<String, dynamic>>> queued() async {
    final rows = await repo.db.outboxAll(limit: 100);
    return [
      for (final r in rows)
        Map<String, dynamic>.from(jsonDecode(r.payload) as Map),
    ];
  }

  test('a part-watched offline stop is queued, then replayed as a resume point',
      () async {
    svc.debugHttpAdapter = _Offline();
    await svc.scrobble('stop', 'The Show',
        isShow: true, season: 2, episode: 5, progressPct: 42);

    final ops = await queued();
    expect(ops.single['op'], 'progress',
        reason: 'the half-watched episode has to survive the dead network');
    expect(ops.single['progress'], 42);

    final online = _Online();
    svc.debugHttpAdapter = online;
    await svc.flushOutbox();

    final pause =
        online.posts.where((p) => p.path.contains('/scrobble/pause')).toList();
    expect(pause, hasLength(1));
    expect(pause.single.body['progress'], 42);
    expect(pause.single.body['episode'], {'season': 2, 'number': 5});
    expect(await queued(), isEmpty, reason: 'a sent op must leave the queue');
  });

  test('a watched offline stop still queues the history write', () async {
    svc.debugHttpAdapter = _Offline();
    await svc.scrobble('stop', 'The Show',
        isShow: true, season: 2, episode: 5, progressPct: 93);

    final ops = await queued();
    expect(ops.single['op'], 'history_add');

    final online = _Online();
    svc.debugHttpAdapter = online;
    await svc.flushOutbox();

    expect(online.posts.single.path, contains('/sync/history'));
    expect(await queued(), isEmpty);
  });

  test('only the newest checkpoint for an episode is kept', () async {
    svc.debugHttpAdapter = _Offline();
    for (final pct in [12.0, 30.0, 55.0]) {
      await svc.scrobble('stop', 'The Show',
          isShow: true, season: 2, episode: 5, progressPct: pct);
    }
    // A different episode is a different resume point — never coalesced away.
    await svc.scrobble('stop', 'The Show',
        isShow: true, season: 2, episode: 6, progressPct: 20);

    final ops = await queued();
    expect(ops, hasLength(2));
    expect(ops.first['progress'], 55,
        reason: 'replaying 12% after 55% would rewind the resume point');
    expect(ops.last['episode'], 6);
  });

  test('a checkpoint Trakt has already moved past is dropped, not replayed',
      () async {
    svc.debugHttpAdapter = _Offline();
    await svc.scrobble('stop', 'The Show',
        isShow: true, season: 2, episode: 5, progressPct: 42);

    // The TV watched the same episode further along AFTER this was queued.
    final online = _Online(playback: [
      {
        'type': 'episode',
        'progress': 88.0,
        'paused_at': DateTime.now()
            .toUtc()
            .add(const Duration(minutes: 5))
            .toIso8601String(),
        'show': {'title': 'The Show', 'year': 2019},
        'episode': {'season': 2, 'number': 5},
      }
    ]);
    svc.debugHttpAdapter = online;
    await svc.flushOutbox();

    expect(online.posts.where((p) => p.path.contains('/scrobble/pause')),
        isEmpty,
        reason: 'a resume point may only ever move forward');
    expect(await queued(), isEmpty, reason: 'and the stale op is retired');
  });

  test('finishing an episode retires the half-way checkpoint for it', () async {
    svc.debugHttpAdapter = _Offline();
    await svc.scrobble('stop', 'The Show',
        isShow: true, season: 2, episode: 5, progressPct: 40);
    // ...picked it back up later in the flight and watched it out.
    await svc.scrobble('stop', 'The Show',
        isShow: true, season: 2, episode: 5, progressPct: 96);

    final ops = await queued();
    expect(ops.single['op'], 'history_add',
        reason: 'a resume point on a finished episode would be a regression');

    final online = _Online();
    svc.debugHttpAdapter = online;
    await svc.flushOutbox();

    expect(online.posts.where((p) => p.path.contains('/scrobble/pause')),
        isEmpty);
    expect(online.posts.single.path, contains('/sync/history'));
  });

  test('a periodic pause checkpoint survives a dead network too', () async {
    // The mid-playback checkpoint: a long film on a flaky link must not have
    // to reach the end of itself before Trakt learns anything.
    svc.debugHttpAdapter = _Offline();
    await svc.scrobble('pause', 'The Film', progressPct: 18);

    final ops = await queued();
    expect(ops.single['op'], 'progress');
    expect(ops.single['isShow'], isFalse);

    final online = _Online();
    svc.debugHttpAdapter = online;
    await svc.flushOutbox();

    final pause =
        online.posts.where((p) => p.path.contains('/scrobble/pause')).toList();
    expect(pause, hasLength(1));
    expect(pause.single.body['movie'],
        {'ids': {'trakt': 7, 'slug': 'the-show'}});
    expect(pause.single.body['progress'], 18);
  });

  test('an hour of offline checkpoints is ONE queued row', () async {
    svc.debugHttpAdapter = _Offline();
    for (var pct = 5; pct <= 60; pct += 5) {
      await svc.scrobble('pause', 'The Film', progressPct: pct.toDouble());
    }

    final ops = await queued();
    expect(ops, hasLength(1),
        reason: 'checkpoints coalesce, or a long film floods the queue');
    expect(ops.single['progress'], 60, reason: 'and it is the newest position');
  });

  test('a start scrobble is never queued', () async {
    svc.debugHttpAdapter = _Offline();
    await svc.scrobble('start', 'The Film', progressPct: 30);
    expect(await queued(), isEmpty,
        reason: 'replaying a stale "watching now" hours later is a lie');
  });

  test('a still-offline flush leaves the queue intact for the next try',
      () async {
    svc.debugHttpAdapter = _Offline();
    await svc.scrobble('stop', 'The Show',
        isShow: true, season: 2, episode: 5, progressPct: 42);
    await svc.flushOutbox();

    expect(await queued(), hasLength(1));
  });
}
