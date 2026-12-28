// TEMPORARY A/B: real Lumen shelves, scrolled, on whichever renderer is active.
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lumen/aurora/aurora_theme.dart';
import 'package:lumen/aurora/widgets/aurora_cards.dart';
import 'package:lumen/aurora/widgets/aurora_shelf.dart';
import 'package:lumen/data/models/models.dart';
import 'package:lumen/platform/windows_setup.dart';
import 'package:lumen/state/downloads.dart';
import 'package:lumen/state/providers.dart';

late String base;
Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  await initWindows();
  final art = await File(args[1]).readAsBytes();
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  base = 'http://127.0.0.1:${server.port}';
  server.listen((r) async {
    r.response.headers.contentType = ContentType('image', 'png');
    r.response.add(art);
    await r.response.close();
  });
  final frames = <ui.FrameTiming>[];
  WidgetsBinding.instance.addTimingsCallback(frames.addAll);
  var first = 0;
  WidgetsBinding.instance.addPostFrameCallback(
      (_) => first = DateTime.now().millisecondsSinceEpoch);
  final scroll = ScrollController();
  runApp(ProviderScope(
    overrides: [
      watchedIdsProvider.overrideWith((ref) async => <int>{}),
      progressFractionsProvider.overrideWith((ref) async => <int, double>{}),
      downloadedTitleKeysProvider.overrideWithValue(<String>{}),
    ],
    child: MaterialApp(
      theme: Aurora.theme(),
      home: Scaffold(
        body: ListView.builder(
          controller: scroll,
          itemCount: 60,
          itemBuilder: (_, row) => AuroraShelf<StreamItem>(
            title: 'Row $row',
            rowHeight: 270 * 9 / 16 + 10,
            items: [
              for (var i = 0; i < 12; i++)
                StreamItem(
                    playlistId: 1,
                    kind: StreamKind.movie,
                    name: 'Title $row $i',
                    url: '',
                    logo: '$base/${i % 6}.png')
            ],
            itemBuilder: (_, it, i) =>
                AuroraWideCard(item: it, width: 270, onTap: () {}),
          ),
        ),
      ),
    ),
  ));
  await Future<void>.delayed(const Duration(seconds: 4));
  frames.clear();
  final sw = Stopwatch()..start();
  await scroll.animateTo(5000,
      duration: const Duration(seconds: 12), curve: Curves.linear);
  final secs = sw.elapsedMilliseconds / 1000;
  await Future<void>.delayed(const Duration(seconds: 2));
  double p(List<int> l, double q) =>
      (l..sort())[((l.length - 1) * q).round()] / 1000;
  final r = [for (final f in frames) f.rasterDuration.inMicroseconds];
  final b = [for (final f in frames) f.buildDuration.inMicroseconds];
  File(args[0]).writeAsStringSync(jsonEncode({
    'impeller': ui.ImageFilter.isShaderFilterSupported,
    'firstFrameEpochMs': first,
    'frames': r.length,
    'fps': r.length / secs,
    'raster_p50': p(r, .5), 'raster_p95': p(r, .95),
    'build_p50': p(b, .5), 'build_p95': p(b, .95),
  }));
  exit(0);
}
