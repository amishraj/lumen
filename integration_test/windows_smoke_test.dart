import 'dart:io';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:lumen/aurora/player/aurora_player.dart';
import 'package:lumen/data/db/app_database.dart';
import 'package:lumen/data/models/models.dart';
import 'package:lumen/platform/app_storage.dart';
import 'package:lumen/platform/desktop_window.dart';
import 'package:lumen/platform/windows_setup.dart';
import 'package:lumen/state/downloads.dart';
import 'package:lumen/state/playback_engine.dart';
import 'package:media_kit/media_kit.dart' hide Playlist;

/// The parts of Lumen that are different on Windows, exercised for real:
/// bundled SQLite, bundled TLS roots, libmpv playback, downloads, full screen.
///
///     flutter test integration_test -d windows \
///       --dart-define=FIXTURES=C:/path/to/integration_test/fixtures
const _fixtures = String.fromEnvironment('FIXTURES',
    defaultValue: 'integration_test/fixtures');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer server;
  late String clipUrl;

  setUpAll(() async {
    await initWindows();
    MediaKit.ensureInitialized();

    final clip = await File('$_fixtures/clip.mp4').readAsBytes();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    clipUrl = 'http://127.0.0.1:${server.port}/clip.mp4';
    server.listen((req) async {
      final res = req.response
        ..headers.contentType = ContentType('video', 'mp4')
        ..headers.set('accept-ranges', 'bytes');
      var from = 0;
      final range = RegExp(r'bytes=(\d+)-')
          .firstMatch(req.headers.value('range') ?? '');
      if (range != null) {
        from = int.parse(range.group(1)!);
        res
          ..statusCode = HttpStatus.partialContent
          ..headers.set('content-range',
              'bytes $from-${clip.length - 1}/${clip.length}');
      }
      res.contentLength = clip.length - from;
      try {
        res.add(clip.sublist(from));
        await res.close();
      } catch (_) {/* player hung up */}
    });
  });

  tearDownAll(() => server.close(force: true));

  Future<void> waitFor(
      WidgetTester tester, String what, bool Function() done) async {
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (!done()) {
      if (DateTime.now().isAfter(deadline)) {
        final v = tester.view;
        fail('Timed out: $what (view ${v.physicalSize}, '
            'display ${v.display.size}, dpr ${v.devicePixelRatio}, '
            'full screen ${DesktopWindow.fullscreen.value})');
      }
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
    }
  }

  testWidgets('draws with Skia, not Impeller', (tester) async {
    // Only Impeller supports shader image filters. See windows/runner/main.cpp.
    expect(ImageFilter.isShaderFilterSupported, isFalse);
  });

  testWidgets('database opens in Local AppData, with full-text search',
      (tester) async {
    final db = await AppDatabase.open();
    expect(db.ftsAvailable, isTrue);
    final dir = (await appDataDirectory()).path;
    expect(dir.toLowerCase(),
        startsWith(Platform.environment['LOCALAPPDATA']!.toLowerCase()));
    expect(File('$dir/lumen.db').existsSync(), isTrue);
  });

  testWidgets('bundled roots alone can verify the account server',
      (tester) async {
    // No system roots: this is the fresh PC whose store is still empty.
    final pem = await rootBundle.load('assets/certs/cacert.pem');
    final client = HttpClient(
        context: SecurityContext(withTrustedRoots: false)
          ..setTrustedCertificatesBytes(pem.buffer.asUint8List()));
    final req = await client
        .getUrl(Uri.parse('https://lumen-api.amishu197.workers.dev/'));
    final res = await req.close();
    await res.drain<void>();
    client.close();
    expect(res.statusCode, greaterThan(0));
  });

  testWidgets('download, then play it in the real player, full screen',
      (tester) async {
    // Here, not in setUpAll: the test binding drops keyboard handlers between
    // tests.
    DesktopWindow.install();
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final manager = container.read(downloadManagerProvider.notifier);
    const key = 'movie:windowssmoketest';

    await manager.enqueue(
        key: key, title: 'Smoke test', isEpisode: false, url: clipUrl);
    await waitFor(tester, 'download', () => manager.isReady(key));
    final path = await manager.playablePath(key);
    expect(path, isNotNull);
    expect(isLocalMediaPath(path!), isTrue);
    expect(File(path).lengthSync(),
        File('$_fixtures/clip.mp4').lengthSync());

    for (final url in [clipUrl, path]) {
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: AuroraPlayerScreen(
            key: ValueKey(url),
            item: StreamItem(
                playlistId: 0, kind: StreamKind.movie, name: 'Clip', url: url),
          ),
        ),
      ));
      final player = PlaybackEngine.instance.player;
      await waitFor(tester, 'playback of $url',
          () => player.state.position > const Duration(milliseconds: 700));
      expect(player.state.width, 320);

      final windowed = tester.view.physicalSize;
      await tester.sendKeyEvent(LogicalKeyboardKey.f11);
      await waitFor(tester, 'full screen',
          () => tester.view.physicalSize == tester.view.display.size);
      expect(DesktopWindow.fullscreen.value, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await waitFor(tester, 'windowed',
          () => tester.view.physicalSize == windowed);

      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(PlaybackEngine.instance.stopPlayback);
    }

    manager.delete(key);
    await waitFor(tester, 'delete', () => !File(path).existsSync());
  });
}
