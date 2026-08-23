import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/data/db/app_database.dart';
import 'package:lumen/data/models/models.dart';
import 'package:lumen/data/repositories/library_repository.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// The debrid-only placeholder source is never synced (it carries no
/// information), so signing in on a new device delivered the Real-Debrid token
/// and no playlist at all — and the boot router requires a playlist. The user
/// sat on the welcome screen, signed in, with nothing to press.
///
/// It has to be DERIVED from what did arrive.
void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late LibraryRepository repo;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('lumen_sentinel_test');
    AppDatabase.resetForTest();
    repo = LibraryRepository(
        await AppDatabase.open(overridePath: '${dir.path}/lumen.db'));
  });

  tearDown(() async {
    AppDatabase.resetForTest();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('a pulled debrid token with no source recreates the placeholder',
      () async {
    // Exactly the state a fresh device is in after signing in: credentials
    // arrived, no `src` doc ever existed to arrive with them.
    await repo.setSetting('rd_token', 'abc123');
    await repo.setSetting('rd_enabled', '1');
    expect(await repo.playlists(), isEmpty);

    expect(await repo.ensureDebridPlaceholder(), isTrue);
    final lists = await repo.playlists();
    expect(lists.length, 1);
    expect(isDebridSentinel(lists.single), isTrue);
  });

  test('idempotent — a second pull does not add a second placeholder',
      () async {
    await repo.setSetting('rd_token', 'abc123');
    await repo.ensureDebridPlaceholder();
    expect(await repo.ensureDebridPlaceholder(), isFalse);
    expect((await repo.playlists()).length, 1);
  });

  test('never invents a source when one already exists', () async {
    await repo.setSetting('rd_token', 'abc123');
    await repo.addPlaylist(const Playlist(
      name: 'My IPTV',
      kind: SourceKind.m3u,
      url: 'http://example.com/list.m3u',
      createdAt: 0,
    ));
    expect(await repo.ensureDebridPlaceholder(), isFalse);
    expect((await repo.playlists()).length, 1);
  });

  test('no token, no placeholder — onboarding is the correct screen then',
      () async {
    expect(await repo.ensureDebridPlaceholder(), isFalse);
    expect(await repo.playlists(), isEmpty);
  });

  test('an explicit opt-out blocks it, an unwritten flag does not', () async {
    await repo.setSetting('rd_token', 'abc123');
    await repo.setSetting('rd_enabled', '0');
    expect(await repo.ensureDebridPlaceholder(), isFalse);

    // The flag was never written on this device — a token alone is enough,
    // or a setup that predates the flag strands the user.
    await repo.db.db.delete('app_settings', where: "key='rd_enabled'");
    expect(await repo.getSetting('rd_enabled'), isNull);
    expect(await repo.ensureDebridPlaceholder(), isTrue);
  });
}
