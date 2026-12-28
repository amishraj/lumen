import 'dart:async';
import 'dart:io' show Directory, Platform;
import 'dart:io' as io show File;

import 'package:file/file.dart' show File;
import 'package:file/local.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../platform/app_storage.dart';

/// Shared, generously-sized on-disk cache for all artwork (posters, backdrops,
/// channel logos).
///
/// The default `CachedNetworkImage` manager caps at **200** objects with a 30-day
/// stale window — far too small for a library of thousands of covers: the LRU
/// evicts art almost immediately, so every launch re-downloads everything and
/// the UI "loads for ages". This raises the cap dramatically and lengthens
/// retention, so once a cover is fetched it stays on disk across sessions and
/// the app opens instantly.
class LumenImageCache {
  LumenImageCache._();

  static const _key = 'lumenArtCache';

  static final CacheManager instance = _create();

  static CacheManager _create() {
    final files = ArtFileSystem(_artDirectory);
    return CacheManager(
      Config(
        _key,
        stalePeriod: const Duration(days: 60),
        // Desktops have the disk for a deep library; phones and TV boxes don't.
        maxNrOfCacheObjects:
            Platform.isWindows || Platform.isMacOS ? 8000 : 3000,
        // Named explicitly because the package's own default on Windows is a
        // JSON file it re-encodes in full, on the UI thread, after every burst
        // of image loads. initWindows() has installed the FFI sqflite factory
        // by the time any artwork is drawn, so SQLite works there too.
        repo: ArtIndex(files, databaseName: _key),
        fileSystem: files,
        fileService: ArtFileService(),
      ),
    );
  }

  /// Where the image files live. The OS cache directory everywhere but
  /// Windows, where that is %TEMP% — which Storage Sense empties.
  static Future<Directory> _artDirectory() async {
    final temp = Directory(p.join((await getTemporaryDirectory()).path, _key));
    if (!Platform.isWindows) return temp;
    unawaited(_removeLegacyWindowsCache(temp));
    return Directory(p.join((await appDataDirectory()).path, _key));
  }

  /// The %TEMP% files and JSON index used up to 2.4.0. Nothing reads them now.
  static Future<void> _removeLegacyWindowsCache(Directory temp) async {
    try {
      if (await temp.exists()) await temp.delete(recursive: true);
      final support = await getApplicationSupportDirectory();
      final index = io.File(p.join(support.path, '$_key.json'));
      if (await index.exists()) await index.delete();
    } catch (_) {/* in use or already gone — only disk space is at stake */}
  }
}

/// Stores artwork in a directory of our choosing (the package hard-codes the
/// system temp directory).
class ArtFileSystem implements FileSystem {
  ArtFileSystem(this._locate);

  final Future<Directory> Function() _locate;
  late final Future<Directory> _dir = _locate();

  @override
  Future<File> createFile(String name) async {
    final dir = await _dir;
    // The OS may clear a cache directory while the app is running.
    if (!await dir.exists()) await dir.create(recursive: true);
    return const LocalFileSystem().file(p.join(dir.path, name));
  }
}

/// The cache index, which also deletes the files of the entries it drops.
///
/// flutter_cache_manager 3.4.1 evicts by deleting `File(relativePath)` —
/// relative to the *process* directory, where the file never is — so evicted
/// images stayed on disk with nothing left pointing at them.
class ArtIndex extends CacheObjectProvider {
  ArtIndex(this._files, {super.path, super.databaseName});

  final FileSystem _files;

  @override
  Future<int> deleteAll(Iterable<int> ids) async {
    final drop = ids.toSet();
    if (drop.isEmpty) return 0;
    for (final o in await getAllObjects()) {
      if (!drop.contains(o.id)) continue;
      try {
        final f = await _files.createFile(o.relativePath);
        if (await f.exists()) await f.delete();
      } catch (_) {/* still open on Windows — the entry goes regardless */}
    }
    return super.deleteAll(drop);
  }
}

/// Fetches artwork, holding every image for at least [minValidity].
///
/// IPTV panels commonly serve logos with `no-cache` or a few minutes of
/// `max-age`. Taken literally that re-downloads the same poster each time its
/// card is drawn, even with a good copy already on disk.
class ArtFileService extends HttpFileService {
  ArtFileService({super.httpClient});

  static const minValidity = Duration(days: 30);

  @override
  Future<FileServiceResponse> get(String url,
          {Map<String, String>? headers}) async =>
      _LongLived(await super.get(url, headers: headers));
}

class _LongLived implements FileServiceResponse {
  _LongLived(this._inner);

  final FileServiceResponse _inner;
  final DateTime _floor = DateTime.now().add(ArtFileService.minValidity);

  @override
  DateTime get validTill {
    final v = _inner.validTill;
    return v.isAfter(_floor) ? v : _floor;
  }

  @override
  Stream<List<int>> get content => _inner.content;
  @override
  int? get contentLength => _inner.contentLength;
  @override
  int get statusCode => _inner.statusCode;
  @override
  String? get eTag => _inner.eTag;
  @override
  String get fileExtension => _inner.fileExtension;
}
