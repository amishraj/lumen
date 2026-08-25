import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../repositories/library_repository.dart';
import '../../state/providers.dart';
import 'tmdb_service.dart';
import 'trakt_service.dart';

/// Real-Debrid integration. The user pastes their private API token
/// (real-debrid.com/apitoken) in Settings and flips the enable switch; streams
/// are then resolved per-title through the Torrentio addon with the RD token
/// configured, which returns direct, RD-cached HTTPS links the player can use.
///
/// The token is stored only in the local app database and sent only to
/// api.real-debrid.com and torrentio (which needs it to build RD links) —
/// never anywhere else.
class RealDebridService {
  RealDebridService(this._repo);
  final LibraryRepository _repo;

  static const _api = 'https://api.real-debrid.com/rest/1.0';
  static const _oauth = 'https://api.real-debrid.com/oauth/v2';
  static const _torrentio = 'https://torrentio.strem.fun';

  /// Real-Debrid's published client id for open-source apps — used only to
  /// start the device flow; RD then issues per-user credentials.
  static const _openSourceClientId = 'X245A4XAIBGVM';

  final _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 15),
    receiveTimeout: const Duration(seconds: 30),
    validateStatus: (s) => s != null && s < 500,
  ));

  Future<String?> token() => _repo.getSetting('rd_token');

  /// Manual API-token path (real-debrid.com/apitoken). Clears any OAuth
  /// session state — private tokens don't expire or refresh.
  Future<void> saveToken(String t) async {
    await _repo.setSetting('rd_token', t.trim());
    await _repo.setSetting('rd_refresh_token', null);
    await _repo.setSetting('rd_oauth_client_id', null);
    await _repo.setSetting('rd_oauth_client_secret', null);
    await _repo.setSetting('rd_token_expires_at', null);
  }

  // ---- Device-code OAuth (Trakt-style "enter a code") ---------------------

  /// Step 1: get a short code for the user to enter at real-debrid.com/device.
  Future<RdDeviceCode> requestDeviceCode() async {
    final res = await _dio.get('$_oauth/device/code', queryParameters: {
      'client_id': _openSourceClientId,
      'new_credentials': 'yes',
    });
    if (res.statusCode != 200) {
      throw Exception('Real-Debrid rejected the request (${res.statusCode}).');
    }
    final d = res.data is String ? jsonDecode(res.data) : res.data;
    return RdDeviceCode(
      deviceCode: '${d['device_code']}',
      userCode: '${d['user_code']}',
      verificationUrl:
          '${d['verification_url'] ?? 'https://real-debrid.com/device'}',
      intervalSecs: (d['interval'] as num?)?.toInt() ?? 5,
      expiresInSecs: (d['expires_in'] as num?)?.toInt() ?? 600,
    );
  }

  /// Step 2: poll once. Returns true when the user has authorized — at that
  /// point per-user credentials + tokens are saved and RD is enabled.
  Future<bool> pollDeviceAuth(String deviceCode) async {
    final res = await _dio.get('$_oauth/device/credentials', queryParameters: {
      'client_id': _openSourceClientId,
      'code': deviceCode,
    });
    if (res.statusCode != 200) return false; // 403 = still pending
    final d = res.data is String ? jsonDecode(res.data) : res.data;
    final cid = d is Map ? '${d['client_id'] ?? ''}' : '';
    final secret = d is Map ? '${d['client_secret'] ?? ''}' : '';
    if (cid.isEmpty || secret.isEmpty) return false;
    await _repo.setSetting('rd_oauth_client_id', cid);
    await _repo.setSetting('rd_oauth_client_secret', secret);
    final ok = await _exchangeToken(cid, secret, deviceCode);
    if (ok) await setEnabled(true);
    return ok;
  }

  Future<bool> _exchangeToken(String cid, String secret, String code) async {
    final res = await _dio.post('$_oauth/token',
        data: {
          'client_id': cid,
          'client_secret': secret,
          'code': code,
          'grant_type': 'http://oauth.net/grant_type/device/1.0',
        },
        options: Options(contentType: Headers.formUrlEncodedContentType));
    if (res.statusCode != 200) return false;
    final d = res.data is String ? jsonDecode(res.data) : res.data;
    if (d is! Map || d['access_token'] == null) return false;
    await _repo.setSetting('rd_token', '${d['access_token']}');
    await _repo.setSetting('rd_refresh_token', '${d['refresh_token'] ?? ''}');
    final ttl = (d['expires_in'] as num?)?.toInt() ?? 3600;
    await _repo.setSetting('rd_token_expires_at',
        '${DateTime.now().millisecondsSinceEpoch + ttl * 1000}');
    return true;
  }

  /// OAuth access tokens expire (~1h); refresh transparently. Manual API
  /// tokens (no refresh token stored) pass through untouched.
  Future<String?> freshToken() async {
    final t = await token();
    final refresh = await _repo.getSetting('rd_refresh_token');
    if (t == null || refresh == null || refresh.isEmpty) return t;
    final expiresAt =
        int.tryParse(await _repo.getSetting('rd_token_expires_at') ?? '') ?? 0;
    if (DateTime.now().millisecondsSinceEpoch < expiresAt - 60000) return t;
    final cid = await _repo.getSetting('rd_oauth_client_id');
    final secret = await _repo.getSetting('rd_oauth_client_secret');
    if (cid == null || secret == null) return t;
    try {
      final ok = await _exchangeToken(cid, secret, refresh);
      // await, so a failure here lands in the catch below rather than
      // escaping as an unhandled future and losing the old-token fallback.
      if (ok) return await token();
    } catch (_) {/* keep the old token; RD may still accept it */}
    return t;
  }

  Future<bool> get enabled async =>
      (await _repo.getSetting('rd_enabled')) == '1' &&
      ((await token())?.isNotEmpty ?? false);

  Future<void> setEnabled(bool on) =>
      _repo.setSetting('rd_enabled', on ? '1' : '0');

  /// Fast health probe: does the token authenticate, and is premium active?
  Future<({bool configured, bool ok, String detail})> ping() async {
    final t = await freshToken();
    if (t == null || t.isEmpty) {
      return (configured: false, ok: false, detail: 'No token');
    }
    try {
      final res = await _dio.get('$_api/user',
          options: Options(headers: {'Authorization': 'Bearer $t'}));
      if (res.statusCode == 200) {
        final d = res.data is String ? jsonDecode(res.data) : res.data;
        final premium = d is Map && '${d['type']}' == 'premium';
        final user = d is Map ? '${d['username'] ?? ''}' : '';
        return (
          configured: true,
          ok: premium,
          detail: premium ? '@$user · premium' : 'Not premium'
        );
      }
      return (
        configured: true,
        ok: false,
        detail:
            res.statusCode == 401 ? 'Invalid token' : 'HTTP ${res.statusCode}'
      );
    } catch (_) {
      return (configured: true, ok: false, detail: 'Unreachable');
    }
  }

  /// Junk releases we never offer: cams, telesyncs, screeners, 3D — bad
  /// quality or unwatchable on a normal screen.
  static final _junk = RegExp(
      r'\b(cam(rip)?|hd-?cam|hd-?ts|telesync|\bts\b|telecine|\btc\b|scr(eener)?|dvdscr|workprint|3d)\b',
      caseSensitive: false);

  /// Debrid streams for a title. Curated: only RD-cached (instant) results,
  /// capped at 1080p, junk releases (CAM/TS/screener/3D) removed, and ranked
  /// best-quality-first with the *smallest* file per quality tier first —
  /// high quality without pointless 60 GB remux downloads.
  Future<List<RdStream>> streams(String imdbId,
      {int? season, int? episode}) async {
    final t = await freshToken();
    if (t == null || t.isEmpty) return [];
    final isEpisode = season != null && episode != null;
    final path = isEpisode
        ? '/realdebrid=$t/stream/series/$imdbId:$season:$episode.json'
        : '/realdebrid=$t/stream/movie/$imdbId.json';
    try {
      final res = await _dio.get('$_torrentio$path');
      if (res.statusCode != 200) return [];
      final d = res.data is String ? jsonDecode(res.data) : res.data;
      final list = d is Map ? d['streams'] : null;
      final out = <RdStream>[];
      if (list is List) {
        for (final s in list) {
          if (s is! Map || s['url'] == null) continue;
          final name = '${s['name'] ?? ''}';
          final title = '${s['title'] ?? ''}';
          // Torrentio prefixes uncached results with [RD download]; skip them —
          // they'd start a torrent download instead of playing instantly.
          if (name.contains('download')) continue;
          final quality = _quality(name, title);
          // Cap at 1080p and drop junk releases.
          if (quality == '4K') continue;
          if (_junk.hasMatch('$name $title')) continue;
          out.add(RdStream(
            url: '${s['url']}',
            quality: quality,
            label: title.split('\n').first.trim(),
            size: _size(title),
            sizeMb: _sizeMb(title),
          ));
        }
      }
      // Best quality first; within a tier, smallest file first.
      const rank = {'1080p': 0, '720p': 1, '480p': 2, 'SD': 3};
      out.sort((a, b) {
        final q = (rank[a.quality] ?? 9).compareTo(rank[b.quality] ?? 9);
        if (q != 0) return q;
        return (a.sizeMb ?? 1 << 30).compareTo(b.sizeMb ?? 1 << 30);
      });
      return out;
    } catch (_) {
      return [];
    }
  }

  /// Fetch cached streams for a title and return the smart default pick.
  ///
  /// [preferLike] is the release label of what the user was JUST watching (the
  /// previous episode). When given, a release from the same team/service wins
  /// over the generic smart pick — see [pickLike].
  Future<RdStream?> bestStream(String imdbId,
      {int? season, int? episode, String? preferLike}) async {
    final list = await streams(imdbId, season: season, episode: episode);
    final isEpisode = season != null && episode != null;
    return preferLike == null || preferLike.isEmpty
        ? pickBest(list, isEpisode: isEpisode)
        : pickLike(list, preferLike, isEpisode: isEpisode);
  }

  /// The smart default among candidate streams: a 1080p, non-junk release
  /// inside a sane size band — big enough that the bitrate isn't starved
  /// (a 700 MB "1080p" is a mush of blocks), small enough to start fast and
  /// survive an average connection (no 40 GB remuxes) — preferring one that
  /// advertises English / multi subtitles, then the most compact in-band file.
  static RdStream? pickBest(List<RdStream> list, {bool isEpisode = false}) {
    if (list.isEmpty) return null;
    bool hasEnglishSubs(RdStream s) {
      final l = '${s.label} ${s.size ?? ''}'.toLowerCase();
      return l.contains('multi') ||
          l.contains('.eng') ||
          l.contains('engsub') ||
          l.contains('esub') ||
          l.contains('eng.sub') ||
          l.contains('english') ||
          RegExp(r'\bsubs?\b').hasMatch(l);
    }

    final pool = _sanePool(list, isEpisode: isEpisode);
    for (final s in pool.take(8)) {
      if (hasEnglishSubs(s)) return s;
    }
    return pool.first;
  }

  /// The candidates worth considering at all: 1080p if any exist, then inside
  /// a quality-floor / speed-ceiling size band. Shared by every picker so
  /// "prefer what played last time" can never talk anyone into a 40 GB remux
  /// or a 700 MB block of mush.
  static List<RdStream> _sanePool(List<RdStream> list,
      {required bool isEpisode}) {
    // streams() already sorts best-quality-then-smallest.
    final hd = list.where((s) => s.quality == '1080p').toList();
    final pool = hd.isNotEmpty ? hd : list;
    final minMb = isEpisode ? 250 : 1200;
    final maxMb = isEpisode ? 3000 : 9000;
    final band = pool
        .where((s) =>
            s.sizeMb == null || (s.sizeMb! >= minMb && s.sizeMb! <= maxMb))
        .toList();
    return band.isNotEmpty ? band : pool;
  }

  /// Pick the release most like [previous] — the one the user was watching a
  /// minute ago.
  ///
  /// Episode two of a binge resolving to a different release than episode one
  /// is a visible, annoying change: different encode, different loudness,
  /// often different subtitle timing, sometimes a different audio language
  /// order. Nothing was wrong with either pick in isolation; they just weren't
  /// the same. So the previous release's fingerprint — team first, then
  /// streaming service, source, codec, audio — biases the next one.
  ///
  /// Strictly a tie-breaker WITHIN [_sanePool]: if nothing resembles the last
  /// release (a season where every episode comes from a different team), this
  /// is exactly [pickBest].
  static RdStream? pickLike(List<RdStream> list, String? previous,
      {bool isEpisode = false}) {
    if (list.isEmpty) return null;
    final want = releaseSignature(previous ?? '');
    if (want.isEmpty) return pickBest(list, isEpisode: isEpisode);
    final pool = _sanePool(list, isEpisode: isEpisode);
    RdStream? best;
    var bestScore = 0;
    for (final s in pool) {
      final score = _similarity(want, releaseSignature(s.label));
      // Strictly greater: pool order is already best-first, so an equal score
      // leaves the better-ranked candidate in place.
      if (score > bestScore) {
        bestScore = score;
        best = s;
      }
    }
    return best ?? pickBest(list, isEpisode: isEpisode);
  }

  /// Release-name tags worth matching on, most identifying first.
  static const _services = {
    'amzn', 'nf', 'dsnp', 'atvp', 'hmax', 'hulu', 'pcok', 'stan', 'itv',
    'bbc', 'crav', 'pmtp', 'sho', 'red', 'ma',
  };
  // Ordered most-specific-first — `web-dl` before `web`, `dts-hd` before
  // `dts` — because these are matched as substrings, not tokens.
  static const _sources = [
    'web-dl', 'webdl', 'webrip', 'blu-ray', 'bluray', 'brrip', 'bdrip',
    'hdtv', 'dvdrip', 'remux', 'web',
  ];
  static const _codecs = [
    'x264', 'h.264', 'h264', 'x265', 'h.265', 'h265', 'hevc', 'av1', 'avc',
  ];
  static const _audio = [
    'atmos', 'truehd', 'dts-hd', 'ddp5.1', 'ddp2.0', 'dd5.1', 'eac3', 'ac3',
    'dts', 'aac', 'flac', 'opus',
  ];

  /// Fingerprint of a release name: `{group, service, source, codec, audio}`,
  /// only for the parts it actually declares. Empty for a name that says
  /// nothing useful — which is the signal to fall back to the generic pick.
  static Map<String, String> releaseSignature(String label) {
    final out = <String, String>{};
    if (label.trim().isEmpty) return out;
    final lower = label.toLowerCase();
    // The scene/p2p group is the tail after the final dash — the single most
    // identifying part of a name, and the one that actually predicts "this
    // will look and sound like the last one".
    final tail = RegExp(r'-([a-z0-9]{2,15})\s*$').firstMatch(lower);
    if (tail != null) {
      final g = tail.group(1)!;
      // Not a group: a bare resolution/codec/year that happened to follow a
      // dash (…-1080p, …-x264, …-2019).
      if (!_codecs.contains(g) &&
          !_sources.contains(g) &&
          !RegExp(r'^(\d{3,4}p|\d{4}|s\d+e\d+)$').hasMatch(g)) {
        out['group'] = g;
      }
    }
    // Whole tokens only, so `nf` matches the ".NF." tag and never the "nf"
    // sitting inside a word of the title.
    final tokens = lower.split(RegExp(r'[^a-z0-9]+')).toSet();
    for (final key in _services) {
      if (tokens.contains(key)) {
        out['service'] = key;
        break;
      }
    }
    // These carry punctuation of their own (web-dl, h.264, ddp5.1), so they
    // are matched against the name rather than its tokens. Vocabularies are
    // ordered most-specific-first: `web-dl` must win before the bare `web`,
    // and `dts-hd` before `dts`.
    String? firstIn(List<String> vocab) {
      for (final key in vocab) {
        if (lower.contains(key)) return key;
      }
      return null;
    }

    final source = firstIn(_sources);
    if (source != null) out['source'] = source.replaceAll('-', '');
    final codec = firstIn(_codecs);
    if (codec != null) out['codec'] = codec.replaceAll('.', '');
    final audio = firstIn(_audio);
    if (audio != null) out['audio'] = audio.replaceAll('-', '');
    return out;
  }

  /// How much [have] looks like [want]. Weighted by how much each part
  /// actually predicts "same viewing experience".
  static int _similarity(Map<String, String> want, Map<String, String> have) {
    const weight = {
      'group': 6,
      'service': 3,
      'source': 2,
      'codec': 1,
      'audio': 1,
    };
    var score = 0;
    for (final e in want.entries) {
      if (have[e.key] == e.value) score += weight[e.key] ?? 0;
    }
    return score;
  }

  /// Pick a stream for DOWNLOADING at a target size/fidelity tier.
  ///
  /// Streaming's [pickBest] optimises for "starts fast, looks good on this
  /// connection". A download optimises for "fits on the device and survives a
  /// flight", so the bands are explicit and user-chosen:
  ///
  ///   low    — smallest watchable file: 720p-or-below, floor high enough to
  ///            skip 200 MB mush (movie ≥ 400 MB, episode ≥ 100 MB).
  ///   medium — the streaming smart pick: compact 1080p in a sane band.
  ///   high   — best fidelity that isn't a remux: 1080p, LARGEST file inside
  ///            a hard cap (movie ≤ 12 GB, episode ≤ 4.5 GB).
  ///
  /// Unknown-size entries are only eligible when nothing sized fits — a
  /// download must know roughly what it is about to cost.
  static RdStream? pickForDownload(List<RdStream> list, DownloadQuality q,
      {bool isEpisode = false}) {
    if (list.isEmpty) return null;
    if (q == DownloadQuality.medium) return pickBest(list, isEpisode: isEpisode);

    List<RdStream> tier(bool Function(RdStream) test) =>
        list.where(test).toList();

    if (q == DownloadQuality.low) {
      // Prefer 720p, then 480p/SD, then whatever exists; smallest in band.
      var pool = tier((s) => s.quality == '720p');
      if (pool.isEmpty) {
        pool = tier((s) => s.quality == '480p' || s.quality == 'SD');
      }
      if (pool.isEmpty) pool = list;
      final minMb = isEpisode ? 100 : 400;
      final maxMb = isEpisode ? 1500 : 3000;
      final band = pool
          .where((s) =>
              s.sizeMb != null && s.sizeMb! >= minMb && s.sizeMb! <= maxMb)
          .toList()
        ..sort((a, b) => a.sizeMb!.compareTo(b.sizeMb!));
      if (band.isNotEmpty) return band.first;
      final sized = pool.where((s) => s.sizeMb != null).toList()
        ..sort((a, b) => a.sizeMb!.compareTo(b.sizeMb!));
      return sized.isNotEmpty ? sized.first : pool.first;
    }

    // high
    var pool = tier((s) => s.quality == '1080p');
    if (pool.isEmpty) pool = list;
    final maxMb = isEpisode ? 4500 : 12000;
    final minMb = isEpisode ? 350 : 1500;
    final band = pool
        .where(
            (s) => s.sizeMb != null && s.sizeMb! >= minMb && s.sizeMb! <= maxMb)
        .toList()
      ..sort((a, b) => b.sizeMb!.compareTo(a.sizeMb!)); // largest in band
    if (band.isNotEmpty) return band.first;
    return pickBest(pool, isEpisode: isEpisode) ?? pool.first;
  }

  static String _quality(String name, String title) {
    final all = '$name $title'.toLowerCase();
    if (all.contains('2160') || all.contains('4k')) return '4K';
    if (all.contains('1080')) return '1080p';
    if (all.contains('720')) return '720p';
    if (all.contains('480')) return '480p';
    return 'SD';
  }

  static String? _size(String title) {
    final m = RegExp(r'💾\s*([\d.]+\s*[GM]B)').firstMatch(title);
    return m?.group(1);
  }

  /// Parsed size in MB for compact-file-first sorting.
  static int? _sizeMb(String title) {
    final m = RegExp(r'💾\s*([\d.]+)\s*([GM])B').firstMatch(title);
    if (m == null) return null;
    final v = double.tryParse(m.group(1)!);
    if (v == null) return null;
    return (m.group(2) == 'G' ? v * 1024 : v).round();
  }
}

/// Device-flow code shown to the user (enter at real-debrid.com/device).
class RdDeviceCode {
  final String deviceCode;
  final String userCode;
  final String verificationUrl;
  final int intervalSecs;
  final int expiresInSecs;
  const RdDeviceCode({
    required this.deviceCode,
    required this.userCode,
    required this.verificationUrl,
    required this.intervalSecs,
    required this.expiresInSecs,
  });
}

/// The user's download-size preference (Settings → Downloads). Stored in
/// app_settings as `download_quality`; medium is the default.
enum DownloadQuality {
  low,
  medium,
  high;

  static DownloadQuality parse(String? raw) => switch (raw) {
        'low' => DownloadQuality.low,
        'high' => DownloadQuality.high,
        _ => DownloadQuality.medium,
      };

  String get label => switch (this) {
        DownloadQuality.low => 'Low',
        DownloadQuality.medium => 'Medium',
        DownloadQuality.high => 'High',
      };

  String get hint => switch (this) {
        DownloadQuality.low => 'Smallest files — 720p, quick to fetch',
        DownloadQuality.medium => 'Compact 1080p — the sweet spot',
        DownloadQuality.high => 'Best 1080p available — biggest files',
      };
}

/// One playable debrid stream option.
class RdStream {
  final String url;
  final String quality;
  final String label;
  final String? size;
  final int? sizeMb;
  const RdStream(
      {required this.url,
      required this.quality,
      required this.label,
      this.size,
      this.sizeMb});
}

final realDebridServiceProvider =
    FutureProvider<RealDebridService>((ref) async {
  final repo = await ref.watch(repositoryProvider.future);
  return RealDebridService(repo);
});

/// Whether debrid playback is available (enabled + token present). Bump
/// [rdRevProvider] after changing settings to re-evaluate.
final rdEnabledProvider = FutureProvider<bool>((ref) async {
  ref.watch(rdRevProvider);
  final svc = await ref.watch(realDebridServiceProvider.future);
  return svc.enabled;
});

final rdRevProvider = StateProvider<int>((ref) => 0);

/// Resolve the IMDb id for a title: TMDB external ids when available,
/// falling back to Trakt search (works with just the embedded api key).
Future<String?> imdbIdForTitle(WidgetRef ref, String title,
    {bool isShow = false}) async {
  try {
    final tmdb = await ref.read(tmdbServiceProvider.future);
    final info = await tmdb.lookup(title, isShow: isShow);
    if (info?.imdbId != null && info!.imdbId!.startsWith('tt')) {
      return info.imdbId;
    }
  } catch (_) {/* fall through to Trakt */}
  try {
    final trakt = await ref.read(traktServiceProvider.future);
    final ids = await trakt.idsFor(title, isShow: isShow);
    final imdb = ids?['imdb'];
    if (imdb is String && imdb.startsWith('tt')) return imdb;
  } catch (_) {}
  return null;
}
