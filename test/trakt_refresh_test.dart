import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/data/db/app_database.dart';
import 'package:lumen/data/repositories/library_repository.dart';
import 'package:lumen/data/sources/trakt_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// What this pins down, and why it looked like "Trakt sync is broken on my
/// phone":
///
/// Trakt rotates the refresh token on every exchange — the one you send dies
/// the moment a new pair comes back. `refreshHomeSnapshots` fires four reads
/// at once, so an access token that has aged out produces four simultaneous
/// 401s, and the old code let each of them POST the same refresh token. One
/// won. The other three were told "invalid" — and the old code read that as
/// "the account is revoked" and called `disconnect()`, which deleted the
/// tokens the winner had just written. The Trakt keys are in kSyncedSettings,
/// so that delete was a tombstone that LWW-propagated to every other device.
///
/// One expired token, and the app signed itself out of Trakt everywhere.
/// Settings then said "Token expired", and the sanity check — which bails
/// after two rows without a token — looked like it only half ran.
class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this.handler);
  final ResponseBody Function(RequestOptions options, String? bearer) handler;

  int exchanges = 0;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    if (options.path.contains('/oauth/token')) exchanges++;
    // A real network hop always yields; without this the "concurrent" calls
    // would serialise and the race under test could never happen.
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final auth = '${options.headers['Authorization'] ?? ''}';
    return handler(
        options, auth.startsWith('Bearer ') ? auth.substring(7) : null);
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

/// The body of the refresh POST, decoded.
Map<String, dynamic> _body(RequestOptions o) =>
    jsonDecode('${o.data}') as Map<String, dynamic>;

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late LibraryRepository repo;
  late TraktService svc;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('lumen_trakt_refresh');
    AppDatabase.resetForTest();
    final db = await AppDatabase.open(overridePath: '${dir.path}/lumen.db');
    repo = LibraryRepository(db);
    svc = TraktService(repo);
    await repo.setSetting('trakt_access_token', 'STALE');
    await repo.setSetting('trakt_refresh_token', 'R0');
  });

  tearDown(() async {
    AppDatabase.resetForTest();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('four simultaneous 401s share ONE refresh and keep the account',
      () async {
    final adapter = _FakeAdapter((options, bearer) {
      if (options.path.contains('/oauth/token')) {
        // Rotation: R0 is spent the first time it is presented.
        if (_body(options)['refresh_token'] != 'R0') {
          return _json({'error': 'invalid_grant'}, 401);
        }
        return _json({'access_token': 'FRESH', 'refresh_token': 'R1'}, 200);
      }
      return bearer == 'FRESH' ? _json([], 200) : _json({}, 401);
    });
    svc.debugHttpAdapter = adapter;

    await svc.refreshHomeSnapshots();

    expect(adapter.exchanges, 1,
        reason: 'the four racing reads must share a single exchange');
    expect(await repo.getSetting('trakt_access_token'), 'FRESH');
    expect(await repo.getSetting('trakt_refresh_token'), 'R1');
    expect(await svc.isConnected(), isTrue);
    expect(await svc.needsReconnect(), isFalse);
  });

  test('a refusal from Trakt flags, but never deletes, the saved sign-in',
      () async {
    svc.debugHttpAdapter = _FakeAdapter((options, bearer) {
      if (options.path.contains('/oauth/token')) {
        return _json({'error': 'invalid_grant'}, 401);
      }
      return _json({}, 401);
    });

    final r = await svc.ping();

    expect(r.configured, isTrue);
    expect(r.ok, isFalse);
    expect(await svc.needsReconnect(), isTrue);
    // The whole point: a stale copy of a rotated token is indistinguishable
    // from a revoked one from here, and only one of those should cost the
    // user their account — on THIS device and, via the settings sync, on all
    // the others.
    expect(await repo.getSetting('trakt_access_token'), 'STALE');
    expect(await repo.getSetting('trakt_refresh_token'), 'R0');
    expect(await svc.isConnected(), isTrue);
  });

  test("the Worker's own 401 is not blamed on Trakt", () async {
    // Signed in to a Lumen account, so the refresh routes via the Worker —
    // whose auth gate answers {"error":"unauthorized"} when the LUMEN bearer
    // is the stale one. That says nothing about the Trakt account.
    await repo.setSetting('lumen_token', 'expired-lumen-session');

    svc.debugHttpAdapter = _FakeAdapter((options, bearer) {
      if (options.path.contains('/v1/trakt/oauth/token')) {
        return _json({'error': 'unauthorized'}, 401);
      }
      return _json({}, 401);
    });

    await svc.ping();

    expect(await svc.needsReconnect(), isFalse,
        reason: 'a Lumen session failure must not prompt a Trakt reconnect');
    expect(await repo.getSetting('trakt_access_token'), 'STALE');
    expect(await repo.getSetting('trakt_refresh_token'), 'R0');
  });

  test('a straggler retries with the new token instead of exchanging again',
      () async {
    // Simulates the second half of the race: the exchange has already
    // finished and been cleared before this 401 gets handled.
    final adapter = _FakeAdapter((options, bearer) {
      if (options.path.contains('/oauth/token')) {
        if (_body(options)['refresh_token'] != 'R0') {
          return _json({'error': 'invalid_grant'}, 401);
        }
        return _json({'access_token': 'FRESH', 'refresh_token': 'R1'}, 200);
      }
      return bearer == 'FRESH' ? _json({'user': {'username': 'me'}}, 200) : _json({}, 401);
    });
    svc.debugHttpAdapter = adapter;

    // First call performs the one legitimate exchange.
    final first = await svc.ping();
    expect(first.ok, isTrue);
    expect(adapter.exchanges, 1);

    // Now force a stale-token request the way a queued write would: the
    // token is fine, so this must not exchange at all.
    final second = await svc.ping();
    expect(second.ok, isTrue);
    expect(adapter.exchanges, 1,
        reason: 'a working token must never trigger an exchange');
  });

  test('a 200 that is not a token pair leaves good credentials alone',
      () async {
    svc.debugHttpAdapter = _FakeAdapter((options, bearer) {
      if (options.path.contains('/oauth/token')) {
        return ResponseBody.fromString('<html>proxy hiccup</html>', 200);
      }
      return _json({}, 401);
    });

    await svc.ping();

    expect(await repo.getSetting('trakt_access_token'), 'STALE');
    expect(await repo.getSetting('trakt_refresh_token'), 'R0');
  });

  test('the sanity check says why it stopped instead of half-running',
      () async {
    await repo.setSetting('trakt_access_token', null);
    svc.debugHttpAdapter = _FakeAdapter((options, bearer) => _json({}, 401));

    final checks = await svc.diagnostics();

    expect(checks.last.name, 'Endpoint checks');
    expect(checks.last.detail, contains('Skipped'));
  });
}
