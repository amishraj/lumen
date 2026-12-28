import 'dart:io';

import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/data/image_cache.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Artwork that is on the disk must be drawn from the disk — across restarts,
/// and whatever the IPTV panel's cache headers say — and artwork evicted from
/// the index must leave the disk too.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late HttpServer server;
  var hits = 0;

  setUp(() async {
    HttpOverrides.global = null; // the test binding blocks real sockets
    hits = 0;
    dir = await Directory.systemTemp.createTemp('lumen_img');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) {
      hits++;
      r.response
        ..headers.set('cache-control', 'no-cache')
        ..headers.contentType = ContentType('image', 'png')
        ..add([1, 2, 3])
        ..close();
    });
  });
  tearDown(() async {
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  (CacheManager, ArtIndex) launch() {
    final files = ArtFileSystem(() async => Directory('${dir.path}/art'));
    final index = ArtIndex(files, path: '${dir.path}/index.db');
    return (
      CacheManager(Config('t',
          repo: index, fileSystem: files, fileService: ArtFileService())),
      index
    );
  }

  test('a no-cache image is fetched once, even across a restart', () async {
    final url = 'http://127.0.0.1:${server.port}/a.png';
    final (first, index) = launch();
    await first.getFileStream(url).drain<void>();
    await first.getFileStream(url).drain<void>();
    await index.close();

    final (second, index2) = launch();
    final got = await second.getFileStream(url).toList();
    expect((got.single as FileInfo).source, FileSource.Cache);
    expect(hits, 1);
    await index2.close();
  });

  test('evicting an image deletes its file', () async {
    final (cache, index) = launch();
    await cache.getSingleFile('http://127.0.0.1:${server.port}/a.png');
    final art = Directory('${dir.path}/art');
    expect(art.listSync(), hasLength(1));
    await cache.emptyCache();
    expect(art.listSync(), isEmpty);
    await index.close();
  });
}
