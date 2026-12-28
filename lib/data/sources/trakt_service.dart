import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show compute, visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../repositories/library_repository.dart';
import '../models/models.dart';
import '../../state/providers.dart';
import '../../shared/title_keys.dart' show titleKey;
import '../../shared/title_utils.dart';
import '../sync/auth_service.dart' show lumenApiBase;

/// How many of Trakt's in-progress episodes get seeded into the local
/// `episode_progress` table per pass. Streaming-service integrations (Netflix
/// and friends) can push an account's in-progress list well past a hundred
/// rows; only the most recent handful are ever surfaced, so only those are
/// worth writing and re-grouping on every home build.
const kResumeSeedLimit = 40;

/// Minimal Trakt client using the OAuth **device flow** — ideal for a
/// sideloaded app: the user enters a short code at trakt.tv/activate, no
/// redirect URI needed. Credentials + tokens are persisted in app_settings.
///
/// To use it you create a free API app at https://trakt.tv/oauth/applications
/// (redirect uri can be urn:ietf:wg:oauth:2.0:oob) and paste the client id +
/// secret into Settings → Trakt.
class TraktService {
  TraktService(this._repo);
  final LibraryRepository _repo;

  // Kodi-style embedded credentials. Fill these in (from a single Trakt API app
  // you register once at trakt.tv/oauth/applications) and every user — you and
  // your friends — connects with just a code, no per-user app registration.
  // Leave empty to fall back to in-app credential entry.
  static const _embeddedClientId = 'YGCLH5Z-Uy2kOy4BcKnOFccFwOlDcTnGWaNn3LS7M6w';
  static const _embeddedClientSecret =
      'A-8sJv32VFIUAACM6MfDlhoMZKHq1mFMoaU2765KX_8';

  static const _api = 'https://api.trakt.tv';

  /// Trakt sits behind Cloudflare bot protection, and a request carrying no
  /// User-Agent is answered with an HTML 403 that never reaches Trakt's API at
  /// all. Dart's HTTP client sends none by default.
  ///
  /// The Worker learned this in v2.0.2 (see `server/src/trakt.js`). The app's
  /// OWN direct calls — which is every read, every scrobble, every history
  /// write — never did, so the whole Trakt integration was talking to a
  /// Cloudflare error page. That is where `FormatException: Unexpected
  /// character (at offset 0)` came from: an HTML body being handed to
  /// jsonDecode.
  static const _userAgent = 'Lumen/2.0 (+https://github.com/amishraj/lumen)';

  /// `responseType: plain` keeps Dio out of the parsing business: an error
  /// body that is HTML, or empty, or plain text, must be *reportable* rather
  /// than an opaque DioException thrown from inside the response transformer.
  /// Everything decodes through [_json], which returns null instead of
  /// throwing. Statuses still follow the old rule (5xx throws) so the outbox
  /// keeps telling "server is down, retry" apart from "this op is bad".
  final _dio = Dio(BaseOptions(
    headers: {
      'Content-Type': 'application/json',
      'trakt-api-version': '2',
      'User-Agent': _userAgent,
      'Accept': 'application/json',
    },
    responseType: ResponseType.plain,
    validateStatus: (s) => s != null && s < 500,
  ));

  /// Test seam: swap the transport so a test can drive real request/response
  /// sequences (a 401 storm, a rotated refresh token, the Worker's own auth
  /// failure) through the actual retry logic rather than a re-implementation
  /// of it. See `test/trakt_refresh_test.dart`.
  @visibleForTesting
  set debugHttpAdapter(HttpClientAdapter adapter) =>
      _dio.httpClientAdapter = adapter;

  /// Decode a Trakt response body, or null when it is not JSON (an HTML block
  /// page, a bare "Forbidden", an empty body). Never throws.
  static dynamic _json(Response res) {
    final raw = res.data;
    if (raw == null) return null;
    if (raw is! String) return raw;
    if (raw.trim().isEmpty) return null;
    try {
      return jsonDecode(raw);
    } catch (_) {
      return null;
    }
  }

  /// Plain-English cause for a non-200, for the sanity check and for anything
  /// that surfaces a Trakt failure to the user. Status codes per Trakt's docs.
  static String describeFailure(Response res) {
    final body = res.data is String ? (res.data as String).trim() : '';
    final looksLikeHtml = body.startsWith('<');
    switch (res.statusCode) {
      case 401:
        return 'Unauthorized — the access token expired and could not be '
            'refreshed. Reconnect Trakt.';
      case 403:
        return looksLikeHtml
            ? 'Blocked before reaching Trakt (Cloudflare bot protection).'
            : 'Forbidden — the API key is not valid for this account\'s '
                'token. Run this check again to pick up the current key.';
      case 404:
        return 'Not found on Trakt.';
      case 420:
      case 429:
        return 'Rate limited by Trakt — too many requests. Wait a minute and '
            'try again.';
      default:
        final detail = body.isEmpty
            ? 'empty response body'
            : (looksLikeHtml ? 'an HTML error page' : body.substring(0, body.length.clamp(0, 120)));
        return 'HTTP ${res.statusCode} — $detail';
    }
  }

  /// Where the Worker's Trakt client id is cached once fetched.
  static const _serverClientIdKey = 'trakt_server_client_id';

  /// The client id sent as `trakt-api-key` on every direct Trakt call.
  ///
  /// The order matters, and getting it wrong is invisible from the outside.
  /// Connecting goes through the Worker, which holds the ROTATED credentials
  /// as secrets — so the access token belongs to *that* Trakt app. Every read
  /// then sent the embedded id instead, which is committed to a public repo
  /// and no longer valid. A token from one app presented with another app's
  /// key gets a bare `403 Forbidden`: connected, and every single list empty.
  /// That is the bug the sanity check was reporting.
  ///
  ///   1. credentials the user typed in — an explicit override always wins
  ///   2. the server's client id — the app that actually minted the token
  ///   3. the embedded pair — for a build with no Lumen account behind it
  Future<String?> _clientId() async {
    final saved = await _repo.getSetting('trakt_client_id');
    if (saved != null && saved.isNotEmpty) return saved;
    final server = await _repo.getSetting(_serverClientIdKey);
    if (server != null && server.isNotEmpty) return server;
    return _embeddedClientId.isNotEmpty ? _embeddedClientId : null;
  }

  /// Fetch and cache the Worker's Trakt client id (`GET /v1/trakt/client_id`,
  /// which returns only the PUBLIC half). No-op when signed out of a Lumen
  /// account — there is no server to ask, and the embedded id stands.
  ///
  /// [force] re-fetches even when one is cached, which is how a stale cached
  /// id gets corrected: Trakt announces it as a 403.
  Future<String?> refreshServerClientId({bool force = false}) async {
    if (!force) {
      final cached = await _repo.getSetting(_serverClientIdKey);
      if (cached != null && cached.isNotEmpty) return cached;
    }
    final base = await _oauthProxyBase();
    if (base == null) return null;
    try {
      final res = await _dio.get('$base/v1/trakt/client_id',
          options: await _oauthProxyOptions());
      final d = _json(res);
      final id = d is Map ? '${d['client_id'] ?? ''}' : '';
      if (res.statusCode == 200 && id.isNotEmpty) {
        await _repo.setSetting(_serverClientIdKey, id);
        return id;
      }
    } catch (_) {/* offline — the cached or embedded id stands */}
    return null;
  }

  Future<String?> _clientSecret() async {
    final saved = await _repo.getSetting('trakt_client_secret');
    if (saved != null && saved.isNotEmpty) return saved;
    return _embeddedClientSecret.isNotEmpty ? _embeddedClientSecret : null;
  }

  Future<String?> token() => _repo.getSetting('trakt_access_token');

  Future<bool> isConnected() async => (await token()) != null;

  /// True when credentials are baked in — the UI can then skip the setup form
  /// and offer a single "Connect with Trakt" button (Kodi-style).
  bool get hasEmbeddedCredentials => _embeddedClientId.isNotEmpty;

  /// Exposes the saved client id for prefilling the settings form.
  Future<String?> getClientIdForUi() => _clientId();

  Future<void> saveCredentials(String clientId, String clientSecret) async {
    await _repo.setSetting('trakt_client_id', clientId.trim());
    await _repo.setSetting('trakt_client_secret', clientSecret.trim());
  }

  Future<void> disconnect() async {
    await _repo.setSetting('trakt_access_token', null);
    await _repo.setSetting('trakt_refresh_token', null);
    await _repo.setSetting('trakt_username', null);
    await _setNeedsReconnect(false);
    await _clearCaches();
  }

  /// The Worker's Trakt OAuth proxy, when signed in to a Lumen account. Only
  /// the three endpoints that need the APP SECRET route through it (device
  /// code, device token, refresh) — scrobbles and /sync stay direct on the
  /// user's token. Returns null when signed out (embedded/user creds path).
  Future<String?> _oauthProxyBase() async {
    final t = await _repo.getSetting('lumen_token');
    if (!(t?.isNotEmpty ?? false)) return null;
    return lumenApiBase(_repo);
  }

  /// Surface the server's own explanation instead of a bare status code —
  /// the Worker returns {"error": "..."} for anything it could not forward.
  static String? _proxyError(Response res) {
    try {
      final d = _json(res);
      final e = d is Map ? d['error'] : null;
      return e == null ? null : '$e';
    } catch (_) {
      return null;
    }
  }

  Future<Options> _oauthProxyOptions() async => Options(headers: {
        'authorization':
            'Bearer ${await _repo.getSetting('lumen_token')}',
        'content-type': 'application/json',
      });

  /// Step 1 of the device flow — get a code for the user to enter.
  Future<TraktDeviceCode> requestDeviceCode() async {
    // Pick up the server's client id BEFORE the flow starts, so the key we
    // read with afterwards is the same app that is about to mint the token.
    await refreshServerClientId();
    final proxy = await _oauthProxyBase();
    final Response res;
    if (proxy != null) {
      res = await _dio.post('$proxy/v1/trakt/oauth/device/code',
          data: '{}', options: await _oauthProxyOptions());
    } else {
      final clientId = await _clientId();
      if (clientId == null || clientId.isEmpty) {
        throw Exception('Add your Trakt client id & secret first.');
      }
      res = await _dio.post('$_api/oauth/device/code',
          data: jsonEncode({'client_id': clientId}));
    }
    if (res.statusCode != 200) {
      throw Exception(_proxyError(res) ??
          'Trakt rejected the client id (${res.statusCode}).');
    }
    final d = _json(res);
    return TraktDeviceCode(
      deviceCode: d['device_code'],
      userCode: d['user_code'],
      verificationUrl: d['verification_url'],
      intervalSecs: (d['interval'] ?? 5) as int,
      expiresInSecs: (d['expires_in'] ?? 600) as int,
    );
  }

  /// Step 2 — poll once for the token. Returns true when authorised, false
  /// while still pending, throws on hard failure (expired/denied).
  Future<bool> pollToken(String deviceCode) async {
    final proxy = await _oauthProxyBase();
    final Response res;
    if (proxy != null) {
      res = await _dio.post('$proxy/v1/trakt/oauth/device/token',
          data: jsonEncode({'code': deviceCode}),
          options: await _oauthProxyOptions());
    } else {
      final clientId = await _clientId();
      final clientSecret = await _clientSecret();
      res = await _dio.post('$_api/oauth/device/token',
          data: jsonEncode({
            'code': deviceCode,
            'client_id': clientId,
            'client_secret': clientSecret,
          }));
    }
    switch (res.statusCode) {
      case 200:
        final d = _json(res);
        await _repo.setSetting('trakt_access_token', d['access_token']);
        await _repo.setSetting('trakt_refresh_token', d['refresh_token']);
        await _setNeedsReconnect(false);
        await _clearCaches(); // fresh account — drop any prior snapshots
        await _fetchUsername();
        return true;
      case 400:
        return false; // pending — keep polling
      case 429:
        return false; // slow down — caller already waits the interval
      case 404:
      case 409:
      case 410:
      case 418:
        throw Exception('Trakt authorisation failed (${res.statusCode}).');
      default:
        throw Exception('Trakt error ${res.statusCode}.');
    }
  }

  Future<Map<String, String>> _authHeaders() async {
    final clientId = await _clientId();
    final tok = await token();
    return {
      'trakt-api-key': clientId ?? '',
      if (tok != null) 'Authorization': 'Bearer $tok',
    };
  }

  /// Set when a refresh exchange came back "no" from Trakt itself. Purely
  /// advisory: the tokens stay put, so a device that is merely holding a
  /// rotated-away copy heals on the next sync pull instead of losing the
  /// account. Cleared by any successful refresh or authenticated read.
  static const _needsReconnectKey = 'trakt_needs_reconnect';

  /// In-memory mirror of [_needsReconnectKey]. Every authenticated read
  /// clears the flag on success, and a home refresh is a dozen of those —
  /// none of which should cost a settings round trip once the answer is
  /// known. Nothing else writes the key (it is device-local, deliberately
  /// outside kSyncedSettings), so the mirror cannot go stale.
  bool? _needsReconnectMemo;

  /// True when the last refresh was refused by Trakt and no authenticated
  /// call has succeeded since — i.e. "reconnect" is worth offering, but
  /// nothing has been thrown away yet.
  Future<bool> needsReconnect() async =>
      _needsReconnectMemo ??=
          ((await _repo.getSetting(_needsReconnectKey)) ?? '').isNotEmpty;

  Future<void> _setNeedsReconnect(bool value) async {
    if (_needsReconnectMemo == value) return;
    final was = await needsReconnect();
    _needsReconnectMemo = value;
    if (was != value) {
      await _repo.setSetting(_needsReconnectKey, value ? '1' : null);
    }
  }

  /// The single in-flight refresh exchange, if one is running. See
  /// [_refreshToken] for why this must exist.
  Future<bool>? _refreshInFlight;

  /// Bring the access token up to date after a 401, and say whether the caller
  /// should retry.
  ///
  /// Trakt **rotates** the refresh token on every exchange: the one you send
  /// is dead the moment a new pair comes back. Two things follow, and the app
  /// got both wrong.
  ///
  /// 1. *Concurrent* refreshes cannot each do their own exchange.
  ///    [refreshHomeSnapshots] fires four reads at once and the diagnostics
  ///    run fires six; with an expired access token every one of them 401s in
  ///    the same tick, and every one of them used to POST the same refresh
  ///    token. The first won, the rest were told "invalid" — and the old code
  ///    read that as "the account is dead" and wiped the credentials the
  ///    winner had just written. So the run that was supposed to REPAIR the
  ///    connection is what broke it. Hence the single-flight future, plus the
  ///    [usedToken] check that lets a straggler simply retry with whatever is
  ///    stored now rather than exchanging again.
  ///
  /// 2. A refusal is not proof of revocation, so nothing is deleted here. The
  ///    Trakt tokens are in [kSyncedSettings]: if the TV refreshed an hour
  ///    ago, this phone's copy is stale until the next pull, and `disconnect()`
  ///    would have written a *tombstone* that LWW-propagates — one stale phone
  ///    signing every other device out of Trakt. It sets [_needsReconnectKey]
  ///    instead and leaves the tokens alone.
  Future<bool> _refreshToken({String? usedToken}) async {
    // Someone already replaced the token this request was signed with — a
    // sibling request's exchange, or a pull from another device. Nothing to
    // exchange; retry with what is stored now.
    if (usedToken != null && usedToken.isNotEmpty) {
      final current = await token();
      if (current != null && current.isNotEmpty && current != usedToken) {
        return true;
      }
    }
    final inFlight = _refreshInFlight;
    if (inFlight != null) return inFlight;
    final task = _exchangeRefreshToken();
    _refreshInFlight = task;
    try {
      return await task;
    } finally {
      if (identical(_refreshInFlight, task)) _refreshInFlight = null;
    }
  }

  /// The refresh exchange itself. Never call directly — go through
  /// [_refreshToken] so concurrent callers share one exchange.
  Future<bool> _exchangeRefreshToken() async {
    final refresh = await _repo.getSetting('trakt_refresh_token');
    if (refresh == null || refresh.isEmpty) return false;
    final proxy = await _oauthProxyBase();
    final String? clientId;
    final String? clientSecret;
    if (proxy == null) {
      clientId = await _clientId();
      clientSecret = await _clientSecret();
      if (clientId == null || clientSecret == null) return false;
    } else {
      clientId = clientSecret = null;
    }
    try {
      final Response res;
      if (proxy != null) {
        res = await _dio.post('$proxy/v1/trakt/oauth/token',
            data: jsonEncode({'refresh_token': refresh}),
            options: await _oauthProxyOptions());
      } else {
        res = await _dio.post('$_api/oauth/token',
            data: jsonEncode({
              'refresh_token': refresh,
              'client_id': clientId,
              'client_secret': clientSecret,
              // Trakt requires redirect_uri on the refresh exchange too; the
              // app is registered with the device-flow OOB uri, so match it.
              'redirect_uri': 'urn:ietf:wg:oauth:2.0:oob',
              'grant_type': 'refresh_token',
            }));
      }
      if (res.statusCode == 200) {
        final d = _json(res);
        final access = d is Map ? d['access_token'] : null;
        final rotated = d is Map ? d['refresh_token'] : null;
        // A 200 whose body isn't the token pair (a proxy hiccup, an HTML
        // interstitial) must not overwrite good credentials with null.
        if (access is! String || access.isEmpty) return false;
        await _repo.setSetting('trakt_access_token', access);
        if (rotated is String && rotated.isNotEmpty) {
          await _repo.setSetting('trakt_refresh_token', rotated);
        }
        await _setNeedsReconnect(false);
        return true;
      }
      // A 401 here has two very different authors, and they were being
      // conflated. The Worker gates /v1/trakt/oauth/* behind the LUMEN
      // session and answers {"error":"unauthorized"} when that bearer is the
      // stale one — nothing to do with Trakt, and no reason to touch the
      // Trakt account at all.
      if (res.statusCode == 401 && !_isLumenAuthFailure(res)) {
        // Trakt said no. It may genuinely be revoked, or this may just be a
        // refresh token another device rotated away from us. Flag it; the
        // next sync pull can still repair it, and nothing is deleted.
        await _setNeedsReconnect(true);
      }
    } catch (_) {/* network hiccup — keep the token, try again later */}
    return false;
  }

  /// A 401 authored by the Worker's own auth gate (`{"error":"unauthorized"}`)
  /// rather than forwarded from Trakt. See [_exchangeRefreshToken].
  static bool _isLumenAuthFailure(Response res) =>
      res.statusCode == 401 && _proxyError(res) == 'unauthorized';

  /// Authenticated GET that transparently refreshes an expired access token
  /// once and retries. All read endpoints go through here so a stale token
  /// self-heals instead of blanking the user's Trakt rows.
  Future<Response<dynamic>> _authGet(String url,
      {Map<String, dynamic>? queryParameters}) async {
    // Remember which access token this attempt actually carried: a 401 that
    // raced a sibling's refresh needs a retry, not a second exchange.
    String? sent;
    Future<Response<dynamic>> go() async {
      final headers = await _authHeaders();
      sent = headers['Authorization']?.replaceFirst('Bearer ', '');
      return _dio.get(url,
          queryParameters: queryParameters, options: Options(headers: headers));
    }

    var res = await go();
    if (res.statusCode == 401 && await _refreshToken(usedToken: sent)) {
      res = await go();
    } else if (res.statusCode == 403 && await _recoverKey()) {
      res = await go();
    }
    // The token demonstrably works — retire any "reconnect" prompt raised by
    // an earlier stale-copy refusal.
    if (res.statusCode == 200) unawaited(_setNeedsReconnect(false));
    return res;
  }

  /// A 403 from Trakt means "invalid API key or unapproved app". By far the
  /// commonest cause here is a key that no longer matches the app that minted
  /// the token, so pull the server's current one and let the caller retry
  /// once. Returns true only when the key actually CHANGED — otherwise
  /// retrying would just buy a second identical 403.
  Future<bool> _recoverKey() async {
    if (_recovering) return false;
    _recovering = true;
    try {
      final before = await _clientId();
      await refreshServerClientId(force: true);
      return await _clientId() != before;
    } finally {
      _recovering = false;
    }
  }

  bool _recovering = false;

  /// Authenticated POST with the same self-healing 401 → refresh → retry as
  /// [_authGet]. Every WRITE goes through here: the old raw posts treated an
  /// expired-token 401 as success (validateStatus < 500 never throws), so for
  /// up to three months of token age every watch event was silently lost.
  /// Returns the HTTP status, or null on a transport failure (offline / DNS /
  /// timeout) — callers use that distinction to decide queue vs drop.
  Future<int?> _authPostStatus(String url, Object body) async {
    try {
      String? sent;
      Future<Response<dynamic>> go() async {
        final headers = await _authHeaders();
        sent = headers['Authorization']?.replaceFirst('Bearer ', '');
        return _dio.post(url,
            data: body is String ? body : jsonEncode(body),
            options: Options(headers: headers));
      }

      var res = await go();
      if (res.statusCode == 401 && await _refreshToken(usedToken: sent)) {
        res = await go();
      } else if (res.statusCode == 403 && await _recoverKey()) {
        res = await go();
      }
      return res.statusCode;
    } catch (_) {
      return null; // offline / DNS / timeout — caller queues if it matters
    }
  }

  /// True on a 2xx response. See [_authPostStatus].
  Future<bool> _authPost(String url, Object body) async {
    final code = await _authPostStatus(url, body) ?? 0;
    return code >= 200 && code < 300;
  }

  /// DB-backed **stale-while-revalidate** cache for a Trakt read.
  ///
  /// Returns the cached response instantly when present — even if stale — and
  /// kicks a background refresh so the next launch is up to date (the "content
  /// is populated the moment the app opens, updates land on the once-a-day
  /// strategy" behaviour). Only a cold cache blocks on the network; a failed
  /// refresh keeps the last good snapshot, so the home stays populated offline.
  Future<dynamic> _cachedJson(
    String cacheKey,
    Future<Response<dynamic>> Function() fetcher, {
    Duration ttl = const Duration(hours: 24),
    bool requireConnected = true,
  }) async {
    if (requireConnected && !await isConnected()) return null;
    final now = DateTime.now().millisecondsSinceEpoch;
    dynamic stale;
    final raw = await _repo.getSetting(cacheKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final wrap = jsonDecode(raw) as Map<String, dynamic>;
        stale = wrap['v'];
        if (now - (wrap['at'] as int? ?? 0) < ttl.inMilliseconds) return stale;
      } catch (_) {/* corrupt — refetch */}
    }

    Future<dynamic> fetchStore() async {
      try {
        final res = await fetcher();
        if (res.statusCode != 200) return stale;
        final data = _json(res);
        await _repo.setSetting(
            cacheKey, jsonEncode({'at': now, 'v': data}));
        return data;
      } catch (_) {
        return stale; // keep showing the last good snapshot
      }
    }

    // Have a stale copy → show it now, refresh in the background.
    if (stale != null) {
      unawaited(fetchStore());
      return stale;
    }
    return fetchStore();
  }

  /// Clear all cached Trakt snapshots (on connect/disconnect so a different or
  /// freshly-linked account never shows the previous one's rows).
  Future<void> _clearCaches() => _repo.db.deleteSettingsPrefix('trakt:cache:');

  // ---- Write outbox --------------------------------------------------------
  //
  // The invariant: anything marked watched locally MUST eventually exist on
  // Trakt. A write that fails (offline, expired token mid-refresh, search
  // miss) is queued here as a self-describing op and replayed on the next app
  // open / flush — instead of being silently dropped forever.

  Future<void> _enqueue(Map<String, dynamic> op) async {
    try {
      await _repo.db.outboxAdd(jsonEncode(op));
    } catch (_) {/* the local DB failing is beyond rescue here */}
  }

  /// Enqueue a resume checkpoint, replacing any earlier one for the same item.
  ///
  /// Watch a downloaded season on a flight and every episode close would
  /// otherwise leave its own row; worse, pausing the same episode five times
  /// would queue five checkpoints and replay them in order, so Trakt would
  /// land on whichever was oldest-but-last. Only the newest position for an
  /// item is worth sending, so the previous one is dropped here.
  Future<void> _enqueueCheckpoint(Map<String, dynamic> op) async {
    await _dropQueuedCheckpoints(op);
    await _enqueue(op);
  }

  /// Delete every queued `progress` row describing the same item as [op].
  ///
  /// Also runs before a queued *watch*: once the episode is finished, a
  /// half-way checkpoint for it is noise, and replaying one after the history
  /// write would put a resume point back on something already watched.
  Future<void> _dropQueuedCheckpoints(Map<String, dynamic> op,
      {Set<String> ops = const {'progress'}}) async {
    try {
      for (final row in await _repo.db.outboxAll(limit: 400)) {
        Map<String, dynamic> old;
        try {
          old = Map<String, dynamic>.from(jsonDecode(row.payload) as Map);
        } catch (_) {
          continue;
        }
        if (!ops.contains(old['op'])) continue;
        if (old['title'] != op['title'] ||
            old['season'] != op['season'] ||
            old['episode'] != op['episode']) {
          continue;
        }
        await _repo.db.outboxDelete(row.id);
      }
    } catch (_) {/* coalescing is an optimisation, never a precondition */}
  }

  bool _flushing = false;

  /// Outcome of replaying one queued op.
  static const _opDone = 0; // sent (or already recorded) — delete the row
  static const _opRetry = 1; // deterministic failure — bump, try NEXT row
  static const _opOffline = 2; // transport failure — bump, stop the flush

  /// Replay every queued write. Called on app open (after the token refresh
  /// path has run) and after a successful stop scrobble (connectivity just
  /// proved itself). A transport failure stops the flush (offline — retry
  /// later); a deterministic failure (title with no Trakt match, deleted
  /// show) moves ON to the next row so one bad op can't block every valid
  /// watch event queued behind it. Deterministic failures drop after 5
  /// attempts, transport failures after 25.
  Future<void> flushOutbox() async {
    if (_flushing || !await isConnected()) return;
    _flushing = true;
    _playbackDirty = false;
    try {
      // Paged, because a queue can be much longer than one page: a fortnight
      // of downloads watched offline is a hundred writes, and draining 50 of
      // them per network event meant the rest waited for a trigger that might
      // not come. Only a page that emptied COMPLETELY advances to the next —
      // otherwise a page of stuck rows would be re-read forever.
      const page = 50;
      for (var round = 0; round < 20; round++) {
        final rows = await _repo.db.outboxAll(limit: page);
        if (rows.isEmpty) break;
        var cleared = 0;
        var stop = false;
        for (final row in rows) {
          Map<String, dynamic> op;
          try {
            op = Map<String, dynamic>.from(jsonDecode(row.payload) as Map);
          } catch (_) {
            await _repo.db.outboxDelete(row.id); // corrupt — drop
            cleared++;
            continue;
          }
          final outcome = await _executeOp(op);
          if (outcome == _opDone) {
            await _repo.db.outboxDelete(row.id);
            cleared++;
          } else if (outcome == _opRetry) {
            if (row.attempts >= 5) {
              await _repo.db.outboxDelete(row.id);
              cleared++;
            } else {
              await _repo.db.outboxBumpAttempts(row.id);
            }
            // fall through to the next row — this failure is op-specific
          } else {
            if (row.attempts >= 25) {
              await _repo.db.outboxDelete(row.id);
              cleared++;
            } else {
              await _repo.db.outboxBumpAttempts(row.id);
            }
            stop = true; // offline — stop hammering, retry next flush
            break;
          }
        }
        if (stop || cleared < rows.length || rows.length < page) break;
      }
      // One invalidation for the whole flush, not one per checkpoint: the
      // callers that follow a flush with a snapshot refresh would otherwise
      // re-fetch /sync/playback once per replayed row.
      if (_playbackDirty) {
        _playbackDirty = false;
        await _repo.setSetting('trakt:cache:playback', null);
      }
    } catch (_) {/* next flush retries */} finally {
      _flushing = false;
    }
  }

  /// A queued resume checkpoint reached Trakt during this flush, so the cached
  /// playback snapshot (what Continue Watching reads) is a position behind.
  bool _playbackDirty = false;

  /// Execute one queued op. Ids are resolved at REPLAY time (the enqueue may
  /// have happened fully offline, when no search was possible).
  Future<int> _executeOp(Map<String, dynamic> op) async {
    final title = '${op['title'] ?? ''}';
    if (title.isEmpty) return _opDone; // malformed — treat as done
    final isShow = op['isShow'] == true;
    final year = (op['year'] as num?)?.toInt();
    switch ('${op['op']}') {
      case 'history_add':
        final ids = await idsFor(title, year: year, isShow: isShow);
        if (ids == null) return _opRetry; // no Trakt match (yet)
        final season = (op['season'] as num?)?.toInt();
        final episode = (op['episode'] as num?)?.toInt();
        final watchedAt = '${op['watched_at'] ?? ''}';
        final isEpisode = isShow && season != null && episode != null;
        final Map<String, dynamic> body;
        if (isEpisode) {
          body = {
            'shows': [
              {
                'ids': ids,
                'seasons': [
                  {
                    'number': season,
                    'episodes': [
                      {
                        'number': episode,
                        if (watchedAt.isNotEmpty) 'watched_at': watchedAt,
                      }
                    ],
                  }
                ],
              }
            ]
          };
        } else {
          body = {
            'movies': [
              {'ids': ids, if (watchedAt.isNotEmpty) 'watched_at': watchedAt}
            ]
          };
        }
        final status = await _authPostStatus('$_api/sync/history', body);
        if (status == null) return _opOffline;
        if (status >= 200 && status < 300) {
          // Invalidate the snapshot the write actually changed, so the synced
          // watch shows up on the next read instead of after the 24h TTL.
          if (isEpisode) {
            await _repo.setSetting('trakt:cache:watched:shows', null);
            final sid = ids['trakt'] ?? ids['slug'];
            if (sid != null) {
              await _repo.setSetting('trakt:cache:show_progress:$sid', null);
            }
          } else {
            await _repo.setSetting('trakt:cache:watched:movies', null);
          }
          return _opDone;
        }
        return status >= 500 ? _opOffline : _opRetry;
      case 'history_remove': // movies only: episodes go through 'episodes'
        // Deleting plays can't be undone, so this never trusts a title search:
        // only a film that is really in the history, and unmistakably this one.
        final found = await _watchedMovieIds(title, year);
        if (found == null) return _opOffline;
        if (found.length != 1) return _opDone; // not there, or can't tell which
        final status = await _authPostStatus('$_api/sync/history/remove', {
          'movies': [
            {'ids': found.single}
          ]
        });
        if (status == null || status >= 500) return _opOffline;
        if (status < 200 || status >= 300) return _opRetry;
        await _repo.setSetting('trakt:cache:watched:movies', null);
        return _opDone;
      case 'season':
        return await _postSeason(title, (op['season'] as num?)?.toInt() ?? 0,
                watched: op['watched'] == true)
            ? _opDone
            : _opRetry;
      case 'episodes':
        final raw = op['episodes'];
        final pairs = <(int, int)>[
          if (raw is List)
            for (final e in raw)
              if (e is Map &&
                  e['season'] is num &&
                  e['episode'] is num)
                ((e['season'] as num).toInt(), (e['episode'] as num).toInt()),
        ];
        if (pairs.isEmpty) return _opDone; // malformed — drop
        return await _postEpisodes(title, pairs, watched: op['watched'] == true)
            ? _opDone
            : _opRetry;
      case 'progress':
        return _replayCheckpoint(op, title: title, isShow: isShow, year: year);
      case 'watchlist':
        return await _postWatchlist(title,
                year: year, isShow: isShow, inList: op['inList'] == true)
            ? _opDone
            : _opRetry;
    }
    return _opDone; // unknown op — drop
  }

  /// Replay one queued resume checkpoint as a pause scrobble.
  ///
  /// A resume point may only ever move FORWARD in time. Two rules keep a
  /// checkpoint that sat in the queue from rewriting history: it is dropped
  /// once it is a fortnight old (by then it describes a session nobody is
  /// coming back to), and it is dropped if Trakt already holds a newer
  /// position for the same item — which is what you get when the phone
  /// watched an episode offline and the TV then watched past it online.
  Future<int> _replayCheckpoint(
    Map<String, dynamic> op, {
    required String title,
    required bool isShow,
    int? year,
  }) async {
    final pct = (op['progress'] as num?)?.toDouble() ?? 0;
    if (pct < 1 || pct > 95) return _opDone; // Trakt would ignore it anyway
    final season = (op['season'] as num?)?.toInt();
    final episode = (op['episode'] as num?)?.toInt();
    if (isShow && (season == null || episode == null)) return _opDone;

    final at = DateTime.tryParse('${op['at'] ?? ''}');
    if (at != null &&
        DateTime.now().toUtc().difference(at.toUtc()) >
            const Duration(days: 14)) {
      return _opDone; // too old to be anyone's resume point
    }
    if (at != null && await _traktHasNewerPoint(title, isShow, season, episode, at)) {
      return _opDone; // another device has already moved past this
    }

    final ids = await idsFor(title, year: year, isShow: isShow);
    if (ids == null) return _opRetry; // no Trakt match (yet)
    final status = await _authPostStatus('$_api/scrobble/pause', {
      'progress': pct,
      if (!isShow) 'movie': {'ids': ids},
      if (isShow) 'show': {'ids': ids},
      if (isShow) 'episode': {'season': season, 'number': episode},
    });
    if (status == null) return _opOffline;
    if (status >= 200 && status < 300 || status == 409) {
      _playbackDirty = true;
      return _opDone;
    }
    return status >= 500 ? _opOffline : _opRetry;
  }

  /// Does Trakt already hold a resume point for this item stamped after [at]?
  /// Best-effort and cache-backed: a miss here only means we send a checkpoint
  /// that a later one supersedes, which is the same outcome as before.
  Future<bool> _traktHasNewerPoint(
      String title, bool isShow, int? season, int? episode, DateTime at) async {
    try {
      final needle = title.toLowerCase();
      for (final p in await playback()) {
        if (p.isShow != isShow) continue;
        if (isShow && (p.season != season || p.episode != episode)) continue;
        final t = p.item.title.toLowerCase();
        if (t.isEmpty || !(needle.contains(t) || t.contains(needle))) continue;
        if (p.pausedAt > at.millisecondsSinceEpoch) return true;
      }
    } catch (_) {/* unknown — send it */}
    return false;
  }

  /// Force-refresh the snapshots behind the home rows (resume points, watched
  /// history, watchlist), ignoring their TTLs. Called once per app open so
  /// activity from other devices shows up within seconds of launch instead of
  /// whenever the 6h/24h cache windows happen to lapse. Returns true when any
  /// payload actually changed — the caller invalidates the dependent providers
  /// only then, so an unchanged account costs zero rebuilds.
  Future<bool> refreshHomeSnapshots() async {
    if (!await isConnected()) return false;
    var changed = false;
    Future<void> pull(String cacheKey, String url) async {
      try {
        // The sync endpoints are paginated since the June 2026 API change; an
        // explicit large limit keeps big histories intact in one request.
        final res = await _authGet(url, queryParameters: {'limit': '1000'});
        if (res.statusCode != 200) return;
        // These payloads run to 1000 items each and this fires at T+2s —
        // mid first-scroll — so ALL the decode/encode/compare work happens
        // off the UI isolate. Only the tiny setSetting write comes back.
        final old = await _repo.getSetting(cacheKey);
        final packed = await compute(_packSnapshot, (
          raw: res.data is String ? res.data as String : jsonEncode(res.data),
          old: old,
          at: DateTime.now().millisecondsSinceEpoch,
        ));
        await _repo.setSetting(cacheKey, packed.stored);
        if (!packed.same) changed = true;
      } catch (_) {/* offline — keep the old snapshot */}
    }

    await Future.wait([
      pull('trakt:cache:playback', '$_api/sync/playback'),
      pull('trakt:cache:watched:movies', '$_api/sync/watched/movies'),
      pull('trakt:cache:watched:shows', '$_api/sync/watched/shows'),
      pull('trakt:cache:watchlist', '$_api/sync/watchlist'),
    ]);
    return changed;
  }

  /// Re-pull just the cross-device resume points. Chained after a stop
  /// scrobble so the cached playback snapshot reflects the session that just
  /// ended — without this, "continue watching" overlays could stay up to six
  /// hours behind what the user just watched.
  ///
  /// Returns true when the payload actually differs from what was cached, so
  /// callers can skip invalidating providers on a no-op refresh.
  Future<bool> refreshPlaybackCache() async {
    if (!await isConnected()) return false;
    try {
      final res =
          await _authGet('$_api/sync/playback', queryParameters: {'limit': '1000'});
      if (res.statusCode != 200) return false;
      final data = _json(res);
      final fresh = jsonEncode(data);
      var same = false;
      final old = await _repo.getSetting('trakt:cache:playback');
      if (old != null && old.isNotEmpty) {
        try {
          same = jsonEncode((jsonDecode(old) as Map)['v']) == fresh;
        } catch (_) {/* corrupt — treat as changed */}
      }
      await _repo.setSetting('trakt:cache:playback',
          jsonEncode({'at': DateTime.now().millisecondsSinceEpoch, 'v': data}));
      return !same;
    } catch (_) {
      return false; // best effort
    }
  }

  // ---- Per-title sync ------------------------------------------------------

  /// When each title was last reconciled with Trakt, so opening and closing a
  /// page repeatedly (or bouncing through a series' episodes) can't turn into
  /// a request storm on a slow TV box.
  static final Map<String, int> _titleSyncedAt = {};
  static const _titleSyncCooldown = Duration(seconds: 25);

  /// How stale the cached resume points must be before *opening* a title
  /// re-pulls them.
  static const _playbackMaxAge = Duration(minutes: 2);

  Future<bool> _playbackCacheOlderThan(Duration d) async {
    try {
      final raw = await _repo.getSetting('trakt:cache:playback');
      if (raw == null || raw.isEmpty) return true;
      final at = ((jsonDecode(raw) as Map)['at'] as num?)?.toInt() ?? 0;
      return DateTime.now().millisecondsSinceEpoch - at > d.inMilliseconds;
    } catch (_) {
      return true;
    }
  }

  /// Reconcile ONE title with Trakt, on the way into or out of its page.
  ///
  /// The app-open refresh is a whole-account pull on a schedule; this is the
  /// targeted version — it costs one or two small requests and makes the title
  /// you are actually looking at correct *now*. That matters most on TV boxes,
  /// where the background pull can be minutes behind by the time you've
  /// navigated somewhere.
  ///
  /// * `push` (leaving a title) first drains the write outbox, so anything
  ///   just watched reaches Trakt before we read back.
  /// * Resume points come from a single `/sync/playback` pull.
  /// * For shows the per-show watched-progress cache is dropped so the next
  ///   `watchedEpisodesFor` re-reads it — that's what keeps episode ticks
  ///   honest after watching on another device.
  ///
  /// Returns true when something changed and the caller should refresh its
  /// providers. Rate-limited per title; never throws.
  Future<bool> syncTitle(
    String title, {
    required bool isShow,
    int? year,
    bool push = false,
    bool force = false,
  }) async {
    if (!await isConnected()) return false;
    final key = '${isShow ? 's' : 'm'}:${title.toLowerCase().trim()}';
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!force) {
      final last = _titleSyncedAt[key] ?? 0;
      if (now - last < _titleSyncCooldown.inMilliseconds) return false;
    }
    _titleSyncedAt[key] = now;
    try {
      // Local watch events must land on Trakt BEFORE we read state back, or a
      // just-finished episode reads as still-unwatched and the page flickers
      // back to its old marks.
      if (push) await flushOutbox();
      // Opening a title only re-pulls resume points when the snapshot has
      // actually gone stale — browsing through several titles in a minute
      // shouldn't refetch a 100+ entry playback list each time. Leaving one
      // always refetches: we just changed the state ourselves.
      final changed = (push || await _playbackCacheOlderThan(_playbackMaxAge))
          ? await refreshPlaybackCache()
          : false;
      var refreshedEpisodes = false;
      if (isShow) {
        final ids = await idsFor(title, year: year, isShow: true);
        final showId = ids?['trakt'] ?? ids?['slug'];
        if (showId != null) {
          // Drop the 6h cache and re-read now — one request for one show.
          await _repo.setSetting('trakt:cache:show_progress:$showId', null);
          await watchedEpisodesFor(title, year: year);
          refreshedEpisodes = true;
        }
      }
      // A show always reports true: its episode marks were just re-read, and
      // the provider that renders them has to be told to pick them up. The
      // cooldown above is what keeps that from being expensive.
      return changed || refreshedEpisodes;
    } catch (_) {
      return false;
    }
  }

  Future<void> _fetchUsername() async {
    try {
      final res = await _authGet('$_api/users/settings');
      final d = _json(res);
      final name = d['user']?['username'] ?? d['user']?['name'];
      if (name != null) await _repo.setSetting('trakt_username', '$name');
    } catch (_) {/* non-fatal */}
  }

  Future<String?> username() => _repo.getSetting('trakt_username');

  /// Fast health probe for the top-bar/Sources status: is the account linked
  /// and actually serving data (refreshing the token if needed)?
  Future<({bool configured, bool ok, String detail})> ping() async {
    final tok = await token();
    if (tok == null || tok.isEmpty) {
      return (configured: false, ok: false, detail: 'Not connected');
    }
    try {
      final res = await _authGet('$_api/users/settings');
      if (res.statusCode == 200) {
        final d = _json(res);
        final name =
            d is Map ? (d['user']?['username'] ?? d['user']?['name']) : null;
        return (
          configured: true,
          ok: true,
          detail: name != null ? '@$name' : 'Connected'
        );
      }
      return (
        configured: true,
        ok: false,
        detail: res.statusCode != 401
            ? 'HTTP ${res.statusCode}'
            // "Expired" was the wrong word for the common case: an expired
            // token refreshes itself one line above this. Reaching here means
            // the refresh was refused (say Trakt is), or could not run at all.
            : await needsReconnect()
                ? 'Trakt refused the saved sign-in — reconnect'
                : 'Could not refresh the token — will retry'
      );
    } catch (_) {
      return (configured: true, ok: false, detail: 'Unreachable');
    }
  }

  /// Currently-popular movies (Trakt trending). Public endpoint — needs only
  /// the app's api key, so it works even before the user connects.
  Future<List<TraktItem>> trendingMovies({int limit = 30}) async {
    final clientId = await _clientId();
    if (clientId == null || clientId.isEmpty) return [];
    final list = await _cachedJson(
      'trakt:cache:trending',
      () => _dio.get('$_api/movies/trending',
          queryParameters: {'limit': '$limit'},
          options: Options(headers: {'trakt-api-key': clientId})),
      requireConnected: false, // public endpoint
    );
    final out = <TraktItem>[];
    if (list is List) {
      for (final e in list) {
        final m = e is Map ? e['movie'] : null;
        if (m is Map && m['title'] != null) {
          out.add(TraktItem(
              title: '${m['title']}',
              year: (m['year'] as num?)?.toInt(),
              type: 'movie'));
        }
      }
    }
    return out;
  }

  /// The user's Trakt watchlist (movies + shows), as discovery items.
  /// Same explicit limit as refreshHomeSnapshots' pull of the SAME cache key:
  /// a bare fetch here got page one only (the endpoint paginates now), which
  /// truncated My List after every watchlist toggle AND made the byte-compare
  /// in refreshHomeSnapshots flag a phantom change on every open.
  Future<List<TraktItem>> watchlist() => _itemsFrom(
      '$_api/sync/watchlist', 'trakt:cache:watchlist',
      queryParameters: {'limit': '1000'});

  /// Movies the user has marked watched on Trakt.
  Future<List<TraktItem>> watchedMovies() async {
    try {
      final list = await _cachedJson(
          'trakt:cache:watched:movies',
          () => _authGet('$_api/sync/watched/movies',
              queryParameters: {'limit': '1000'}));
      final out = <TraktItem>[];
      if (list is List) {
        for (final e in list) {
          final m = e is Map ? e['movie'] : null;
          if (m is Map && m['title'] != null) {
            out.add(TraktItem(
                title: '${m['title']}',
                year: (m['year'] as num?)?.toInt(),
                type: 'movie',
                watchedAt: _epochMs(e['last_watched_at'])));
          }
        }
      }
      return out;
    } catch (_) {
      return [];
    }
  }

  /// Ids of every film in the live Trakt history called [title], narrowed by
  /// [year] when it is known. Null when the history couldn't be read.
  Future<List<Map<String, dynamic>>?> _watchedMovieIds(
      String title, int? year) async {
    try {
      final want = titleKey(title);
      if (want.isEmpty) return [];
      final res = await _authGet('$_api/sync/watched/movies',
          queryParameters: {'limit': '1000'});
      final list = res.statusCode == 200 ? _json(res) : null;
      if (list is! List) return null;
      return [
        for (final e in list)
          if (e is Map && e['movie'] is Map)
            if (e['movie'] case final Map m)
              if (m['ids'] is Map &&
                  titleKey('${m['title']}') == want &&
                  yearsAgree(year, (m['year'] as num?)?.toInt()))
                Map<String, dynamic>.from(m['ids'] as Map),
      ];
    } catch (_) {
      return null;
    }
  }

  /// Shows the user has watched (any episodes) on Trakt.
  Future<List<TraktItem>> watchedShows() async {
    try {
      final list = await _cachedJson(
          'trakt:cache:watched:shows',
          () => _authGet('$_api/sync/watched/shows',
              queryParameters: {'limit': '1000'}));
      final out = <TraktItem>[];
      if (list is List) {
        for (final e in list) {
          final m = e is Map ? e['show'] : null;
          if (m is Map && m['title'] != null) {
            out.add(TraktItem(
                title: '${m['title']}',
                year: (m['year'] as num?)?.toInt(),
                type: 'show',
                watchedAt: _epochMs(e['last_watched_at'])));
          }
        }
      }
      return out;
    } catch (_) {
      return [];
    }
  }

  /// The (season, episode) pairs the user has completed on Trakt for the show
  /// matching [title]. Empty when disconnected or the show can't be resolved.
  ///
  /// Uses the per-show progress endpoint (`/shows/{id}/progress/watched`), NOT
  /// `/sync/watched/shows`: as of the June 2026 Trakt API change the sync
  /// endpoint no longer returns any season/episode breakdown by default (and is
  /// now paginated), so the old approach reported every episode as un-watched
  /// for every show. The progress endpoint returns the full season → episode
  /// `completed` map for one show in a single call, always current.
  Future<Set<(int, int)>> watchedEpisodesFor(String title, {int? year}) async {
    if (!await isConnected()) return {};
    try {
      final ids = await idsFor(title, year: year, isShow: true);
      final showId = ids?['trakt'] ?? ids?['slug'];
      if (showId == null) return {};
      final data = await _cachedJson(
        'trakt:cache:show_progress:$showId',
        () => _authGet('$_api/shows/$showId/progress/watched'),
        ttl: const Duration(hours: 6),
      );
      if (data is! Map) return {};
      final out = <(int, int)>{};
      final seasons = data['seasons'];
      if (seasons is List) {
        for (final s in seasons) {
          final sn = (s is Map ? s['number'] : null) as num?;
          final eps = s is Map ? s['episodes'] : null;
          if (sn == null || eps is! List) continue;
          for (final ep in eps) {
            if (ep is! Map) continue;
            final en = (ep['number'] as num?)?.toInt();
            if (en != null && ep['completed'] == true) out.add((sn.toInt(), en));
          }
        }
      }
      // Land the same fact locally, so Continue Watching, resume and
      // next-episode agree with the checks the series screen draws. Cheap
      // and idempotent: rows already watched (or locally un-watched) are
      // skipped, so a cache hit costs one indexed read and no writes.
      unawaited(_repo.db.markEpisodesWatchedFromTrakt([
        for (final (sn, en) in out) episodeKey(cleanTitle(title).title, sn, en),
      ]));
      return out;
    } catch (_) {
      return {};
    }
  }

  /// The user's custom Trakt lists.
  Future<List<TraktList>> lists() async {
    try {
      final list = await _cachedJson(
          'trakt:cache:lists', () => _authGet('$_api/users/me/lists'));
      final out = <TraktList>[];
      if (list is List) {
        for (final e in list) {
          if (e is Map && e['ids'] is Map) {
            out.add(TraktList(
                id: '${(e['ids'] as Map)['trakt']}',
                name: '${e['name'] ?? 'List'}',
                count: (e['item_count'] as num?)?.toInt() ?? 0));
          }
        }
      }
      return out;
    } catch (_) {
      return [];
    }
  }

  Future<List<TraktItem>> listItems(String listId) => _itemsFrom(
      '$_api/users/me/lists/$listId/items/movies,shows',
      'trakt:cache:list:$listId',
      queryParameters: {'limit': '1000'});

  /// Push everything watched on THIS device up to Trakt.
  ///
  /// The merge was only ever half-built: Trakt's history is pulled down on
  /// every open, and new plays go up through the outbox, but anything watched
  /// before the account was linked had no route off the device at all. Connect
  /// Trakt after a month of watching and that month simply never existed.
  ///
  /// Skips what Trakt already has, so it is safe to run repeatedly — and the
  /// local `updated_at` is sent as `watched_at`, so even a duplicate would land
  /// on the same timestamp rather than inventing a second play.
  ///
  /// Returns what it did, for the UI to report honestly.
  Future<({int uploaded, int alreadyThere, bool connected})> uploadLocalHistory({
    void Function(String stage)? onProgress,
  }) async {
    if (!await isConnected()) {
      return (uploaded: 0, alreadyThere: 0, connected: false);
    }
    var uploaded = 0;
    var already = 0;

    onProgress?.call('Reading what you\'ve watched here…');
    final local = await _repo.db.episodeProgressAll();

    // movie title -> when; show title -> {(season, episode): when}
    final movies = <String, int>{};
    final shows = <String, Map<(int, int), int>>{};
    final epPattern = RegExp(r'^(.*)\|s(\d+)e(\d+)$');
    for (final entry in local.entries) {
      if (!entry.value.watched) continue;
      final key = entry.key;
      if (key.startsWith('movie:')) {
        final t = key.substring(6);
        if (t.isNotEmpty) movies[t] = entry.value.updatedAt;
        continue;
      }
      if (key.startsWith('show:')) continue; // a poster marker, not a play
      final m = epPattern.firstMatch(key);
      if (m == null) continue;
      final title = m.group(1)!;
      if (title.isEmpty) continue;
      (shows[title] ??= {})[(int.parse(m.group(2)!), int.parse(m.group(3)!))] =
          entry.value.updatedAt;
    }

    String stamp(int ms) => ms > 0
        ? DateTime.fromMillisecondsSinceEpoch(ms).toUtc().toIso8601String()
        : '';

    // ---- Movies: one snapshot read tells us everything Trakt already has.
    onProgress?.call('Checking your Trakt movies…');
    final onTrakt = <String>{
      for (final m in await watchedMovies()) titleKey(m.title),
    };
    for (final e in movies.entries) {
      if (onTrakt.contains(titleKey(e.key))) {
        already++;
        continue;
      }
      await _enqueue({
        'op': 'history_add',
        'title': e.key,
        'isShow': false,
        'watched_at': stamp(e.value),
      });
      uploaded++;
    }

    // ---- Shows: per-show, because Trakt's watched-progress is per-show.
    // Bounded so an enormous library cannot turn one tap into a thousand
    // requests; the rest goes up on the next run.
    const maxShows = 60;
    var i = 0;
    for (final entry in shows.entries) {
      if (i >= maxShows) break;
      i++;
      onProgress?.call('Checking ${entry.key} ($i/${shows.length})…');
      final have = await watchedEpisodesFor(entry.key);
      final missing = <(int, int)>[];
      for (final ep in entry.value.keys) {
        if (have.contains(ep)) {
          already++;
        } else {
          missing.add(ep);
        }
      }
      if (missing.isEmpty) continue;
      await _enqueue({
        'op': 'episodes',
        'title': entry.key,
        'isShow': true,
        'watched': true,
        'episodes': [
          for (final (sn, en) in missing) {'season': sn, 'episode': en},
        ],
      });
      uploaded += missing.length;
    }

    onProgress?.call('Sending to Trakt…');
    await flushOutbox();
    return (uploaded: uploaded, alreadyThere: already, connected: true);
  }

  /// Live end-to-end sanity check: verifies the token, forces a refresh if the
  /// account call 401s, and reports real HTTP status + counts for each Trakt
  /// endpoint the home screen depends on. Nothing here is swallowed, so the
  /// user can actually see *why* rows are empty.
  Future<List<TraktCheck>> diagnostics() async {
    final out = <TraktCheck>[];

    // Re-pull the server's key first: a mismatched key is the single most
    // likely reason someone is running this check at all, and fixing it here
    // means the probes below report the state AFTER the repair rather than
    // the failure that prompted it.
    await refreshServerClientId(force: true);

    final tok = await token();
    final stale = await needsReconnect();
    out.add(TraktCheck('Access token',
        ok: tok != null && tok.isNotEmpty && !stale,
        detail: (tok == null || tok.isEmpty)
            ? 'none saved — not connected'
            : stale
                ? 'saved, but Trakt refused to refresh it — reconnect'
                : 'present'));
    final cid = await _clientId();
    final fromServer =
        (await _repo.getSetting(_serverClientIdKey))?.isNotEmpty ?? false;
    final userSet =
        (await _repo.getSetting('trakt_client_id'))?.isNotEmpty ?? false;
    out.add(TraktCheck('API key (client id)',
        ok: cid != null && cid.isNotEmpty,
        detail: (cid == null || cid.isEmpty)
            ? 'missing'
            : userSet
                ? 'your own Trakt app'
                : fromServer
                    ? 'from your Lumen account (matches the token)'
                    : 'built-in'));

    if (tok == null || tok.isEmpty) {
      // The run stops here on purpose — every check below is authenticated.
      // Saying so beats a panel that looks like it half-ran.
      out.add(const TraktCheck('Endpoint checks',
          ok: false,
          detail: 'Skipped — connect a Trakt account and run this again.'));
      return out;
    }

    Future<void> probe(String label, String url,
        {bool countList = true}) async {
      try {
        final res = await _authGet(url);
        final d = _json(res);
        final count = countList && d is List ? d.length : null;
        final ok = res.statusCode == 200 && d != null;
        out.add(TraktCheck(label,
            ok: ok,
            status: res.statusCode,
            count: count,
            // Never a raw FormatException again: a body that isn't JSON is a
            // fact about the response, and gets described as one.
            detail: ok
                ? null
                : (res.statusCode == 200
                    ? 'Trakt replied 200 but the body was not JSON.'
                    : describeFailure(res))));
      } catch (_) {
        out.add(TraktCheck(label, ok: false, detail: 'Could not reach Trakt.'));
      }
    }

    // Account: also confirms who we're linked to.
    try {
      final res = await _authGet('$_api/users/settings');
      final d = _json(res);
      final name =
          d is Map ? (d['user']?['username'] ?? d['user']?['name']) : null;
      if (name != null) await _repo.setSetting('trakt_username', '$name');
      out.add(TraktCheck('Account',
          ok: res.statusCode == 200 && name != null,
          status: res.statusCode,
          detail: name != null
              ? '@$name'
              : (res.statusCode == 200
                  ? 'Trakt replied 200 but named no user.'
                  : describeFailure(res))));
    } catch (_) {
      out.add(const TraktCheck('Account',
          ok: false, detail: 'Could not reach Trakt.'));
    }

    await probe('Watchlist', '$_api/sync/watchlist');
    await probe('Custom lists', '$_api/users/me/lists');
    await probe('In-progress (playback)', '$_api/sync/playback');
    await probe('Watched movies', '$_api/sync/watched/movies');
    await probe('Watched shows', '$_api/sync/watched/shows');
    return out;
  }

  /// In-progress playback (resume points) across the user's devices. Cached
  /// for a few hours — local watch progress covers the current session, this
  /// only adds cross-device resume points.
  Future<List<TraktPlayback>> playback() async {
    try {
      final list = await _cachedJson(
          'trakt:cache:playback',
          () => _authGet('$_api/sync/playback',
              queryParameters: {'limit': '1000'}),
          ttl: const Duration(hours: 6));
      final out = <TraktPlayback>[];
      if (list is List) {
        for (final e in list) {
          if (e is! Map) continue;
          final prog = (e['progress'] as num?)?.toDouble();
          if (prog == null) continue;
          final pausedAt =
              DateTime.tryParse('${e['paused_at'] ?? ''}')?.millisecondsSinceEpoch ??
                  0;
          // Trakt returns an in-progress episode as type 'episode' with the
          // title split across a `show` node (the series) and an `episode` node
          // (season/number + the episode's own title). Continue Watching groups
          // on the SHOW title, so read that — reading e[type] here grabbed the
          // episode title ("Ozymandias"), which never matched the library and
          // silently dropped every show.
          final source = _sourceOf(e);
          if ('${e['type']}' == 'episode' || e['show'] is Map) {
            final show = e['show'];
            final ep = e['episode'];
            if (show is! Map || show['title'] == null) continue;
            out.add(TraktPlayback(
              item: TraktItem(
                  title: '${show['title']}',
                  year: (show['year'] as num?)?.toInt(),
                  type: 'show'),
              progress: prog / 100.0,
              season: ep is Map ? (ep['season'] as num?)?.toInt() : null,
              episode: ep is Map ? (ep['number'] as num?)?.toInt() : null,
              pausedAt: pausedAt,
              source: source,
            ));
          } else {
            final node = e['movie'];
            if (node is Map && node['title'] != null) {
              out.add(TraktPlayback(
                item: TraktItem(
                    title: '${node['title']}',
                    year: (node['year'] as num?)?.toInt(),
                    type: 'movie'),
                progress: prog / 100.0,
                pausedAt: pausedAt,
                source: source,
              ));
            }
          }
        }
      }
      return out;
    } catch (_) {
      return [];
    }
  }

  /// Which outside service produced a `/sync/playback` row, when Trakt says so.
  ///
  /// Trakt's documented playback payload carries no provider field — resume
  /// points scrobbled by a player are anonymous. But rows imported by a
  /// streaming-service connection (the Netflix integration, and whatever
  /// follows it) are tagged, and Trakt has moved that tag around, so this
  /// sniffs the plausible spellings rather than hard-coding one. A row that
  /// declares nothing is treated as first-party — never guessed at.
  static const _sourceKeys = ['source', 'provider', 'service', 'app', 'via'];

  static String? _sourceOf(Map e) {
    for (final k in _sourceKeys) {
      final v = e[k];
      if (v is String && v.trim().isNotEmpty) return v.trim();
      // Some shapes nest it: {"source": {"name": "Netflix"}}.
      if (v is Map) {
        final n = v['name'] ?? v['title'] ?? v['slug'];
        if (n is String && n.trim().isNotEmpty) return n.trim();
      }
    }
    return null;
  }

  /// Seed the local per-episode progress table from Trakt's cross-device resume
  /// points. A show the user is mid-way through on another device — or before a
  /// reinstall — then surfaces in Continue Watching through the exact same local
  /// path as on-device activity, with an accurate resume point, and persists
  /// because relinking Trakt re-seeds it. Never overwrites a fresher local row
  /// (compared on Trakt's `paused_at`) or one already finished locally. Returns
  /// true when at least one row was written, so the caller can re-emit the row.
  Future<bool> hydrateEpisodeProgress({int limit = kResumeSeedLimit}) async {
    if (!await isConnected()) return false;
    try {
      final resume = await playback();
      // Newest checkpoints first, then capped. Trakt's streaming-service
      // integrations can push an account's in-progress list into the hundreds;
      // seeding every one of them writes hundreds of rows into
      // `episode_progress` on every open, and Continue Watching then has to
      // group all of them on every build. Only the recent tail is ever shown,
      // so only the recent tail is worth storing.
      final recent = [...resume]
        ..sort((a, b) => b.pausedAt.compareTo(a.pausedAt));
      final existing = await _repo.db.episodeProgressAll();
      var changed = false;
      var seeded = 0;
      for (final p in recent) {
        if (seeded >= limit) break;
        if (!p.isShow || p.season == null || p.episode == null) continue;
        if (p.progress <= 0.02 || p.progress >= 0.97) continue;
        seeded++;
        final ek =
            episodeKey(cleanTitle(p.item.title).title, p.season!, p.episode!);
        final have = existing[ek];
        if (have != null && have.watched) continue; // finished locally already
        // A local row with a real position wins unless Trakt's checkpoint is
        // newer (watched elsewhere since). paused_at == 0 → unknown, don't clobber.
        if (have != null && (p.pausedAt == 0 || have.updatedAt >= p.pausedAt)) {
          continue;
        }
        await _repo.db
            .saveEpisodeProgressFraction(ek, p.progress, updatedAt: p.pausedAt);
        changed = true;
      }
      return changed;
    } catch (_) {
      return false;
    }
  }

  Future<List<TraktItem>> _itemsFrom(String url, String cacheKey,
      {Map<String, dynamic>? queryParameters}) async {
    final list = await _cachedJson(
        cacheKey, () => _authGet(url, queryParameters: queryParameters));
    final out = <TraktItem>[];
    if (list is List) {
      for (final e in list) {
        if (e is! Map) continue;
        final type = '${e['type']}';
        final node = e[type];
        if (node is Map && node['title'] != null) {
          out.add(TraktItem(
            title: '${node['title']}',
            year: (node['year'] as num?)?.toInt(),
            type: type,
          ));
        }
      }
    }
    return out;
  }

  /// Resume point (0..1) for a title from Trakt's cross-device playback store.
  /// Served from the CACHED playback snapshot (refreshed at every app open and
  /// after every stop scrobble) — the old live HTTP call here ran inside the
  /// player's load path, so on a slow link playback visibly started at 0:00
  /// and then jumped when the response landed. Title-matched, best-effort.
  Future<double?> resumeProgress(String title, {bool isShow = false}) async {
    if (!await isConnected()) return null;
    try {
      final needle = title.toLowerCase();
      for (final p in await playback()) {
        if (p.isShow != isShow) continue;
        final t = p.item.title.toLowerCase();
        if (t.isNotEmpty && (needle.contains(t) || t.contains(needle))) {
          return p.progress;
        }
      }
    } catch (_) {/* best effort */}
    return null;
  }

  /// Push a playback progress checkpoint (pause scrobble) so other devices can
  /// resume. progress is 0..100.
  Future<void> savePlayback(String title,
      {int? year, bool isShow = false, required double progressPct}) async {
    if (!await isConnected()) return;
    if (progressPct < 1 || progressPct > 95) return;
    try {
      final type = isShow ? 'show' : 'movie';
      final search = await _dio.get('$_api/search/$type',
          queryParameters: {'query': title, if (year != null) 'years': '$year'},
          options: Options(headers: await _authHeaders()));
      final list =
          _json(search);
      if (list is! List || list.isEmpty) return;
      final node = (list.first as Map)[type];
      if (node is! Map) return;
      await _dio.post('$_api/scrobble/pause',
          data: jsonEncode({
            type: {'ids': node['ids']},
            'progress': progressPct
          }),
          options: Options(headers: await _authHeaders()));
    } catch (_) {/* best effort */}
  }

  /// Best-effort: mark a title watched on Trakt by searching for it first.
  /// IPTV items aren't tied to Trakt ids, so we match on title/year.
  Future<void> markWatched(String title,
      {int? year, bool isShow = false}) async {
    if (!await isConnected()) return;
    try {
      final type = isShow ? 'show' : 'movie';
      final search = await _dio.get('$_api/search/$type',
          queryParameters: {'query': title, if (year != null) 'years': '$year'},
          options: Options(headers: await _authHeaders()));
      final list =
          _json(search);
      if (list is! List || list.isEmpty) return;
      final node = (list.first as Map)[type];
      if (node is! Map) return;
      final ids = node['ids'];
      await _dio.post('$_api/sync/history',
          data: jsonEncode({
            '${type}s': [
              {'ids': ids}
            ]
          }),
          options: Options(headers: await _authHeaders()));
    } catch (_) {/* best effort */}
  }

  /// Mark (or un-mark) a movie watched on Trakt. Never blocks the local
  /// toggle; a write that can't be sent now is queued.
  /// [year] keeps a remake apart from the original.
  Future<void> setMovieWatched(String title,
      {int? year, required bool watched}) async {
    if (!await isConnected()) return;
    final op = <String, dynamic>{
      'op': watched ? 'history_add' : 'history_remove',
      'title': title,
      if (year != null) 'year': year,
      'isShow': false,
      if (watched) 'watched_at': DateTime.now().toUtc().toIso8601String(),
    };
    // Anything already queued for this film describes a state this tap has
    // replaced, and would undo it on replay.
    await _dropQueuedCheckpoints(op,
        ops: const {'progress', 'history_add', 'history_remove'});
    if (await _executeOp(op) != _opDone) await _enqueue(op);
  }

  /// Mark (or un-mark) an entire season watched on Trakt for the show matching
  /// [title]. Never blocks the local toggle; a failed write is QUEUED and
  /// replayed on the next flush instead of silently vanishing.
  Future<void> setSeasonWatched(String title, int season,
      {required bool watched}) async {
    if (!await isConnected()) return;
    final ok = await _postSeason(title, season, watched: watched);
    if (!ok) {
      await _enqueue({
        'op': 'season',
        'title': title,
        'isShow': true,
        'season': season,
        'watched': watched,
      });
    }
  }

  /// Raw season write (also the outbox replay path — must not re-enqueue).
  /// Posts the season to /sync/history (or /remove) — Trakt expands a bare
  /// season to all its episodes — then drops the affected snapshots so the
  /// next read reflects the change instead of the pre-toggle 6h cache.
  /// Set the watched flag on specific episodes of [title] (as (season,
  /// episode) pairs). Queued to the outbox on failure, like every other write,
  /// so the "anything marked watched locally MUST eventually reach Trakt"
  /// invariant holds for the episode editor too.
  ///
  /// Trakt had only a whole-season write before this; the editor needs to move
  /// one episode without touching the other twenty-five.
  Future<void> setEpisodesWatched(String title, List<(int, int)> episodes,
      {required bool watched}) async {
    if (episodes.isEmpty) return;
    if (!await isConnected()) return;
    if (!await _postEpisodes(title, episodes, watched: watched)) {
      await _enqueue({
        'op': 'episodes',
        'title': title,
        'isShow': true,
        'watched': watched,
        'episodes': [
          for (final (s, e) in episodes) {'season': s, 'episode': e},
        ],
      });
    }
  }

  /// Raw episode write (also the outbox replay path — must not re-enqueue).
  Future<bool> _postEpisodes(String title, List<(int, int)> episodes,
      {required bool watched}) async {
    try {
      final ids = await idsFor(title, isShow: true);
      if (ids == null) return false;
      // Group by season so one call covers a mixed selection.
      final bySeason = <int, List<int>>{};
      for (final (s, e) in episodes) {
        (bySeason[s] ??= []).add(e);
      }
      final ok = await _authPost(
        watched ? '$_api/sync/history' : '$_api/sync/history/remove',
        {
          'shows': [
            {
              'ids': ids,
              'seasons': [
                for (final entry in bySeason.entries)
                  {
                    'number': entry.key,
                    'episodes': [
                      for (final n in entry.value) {'number': n},
                    ],
                  },
              ],
            }
          ]
        },
      );
      if (!ok) return false;
      await _repo.setSetting('trakt:cache:watched:shows', null);
      final sid = ids['trakt'] ?? ids['slug'];
      if (sid != null) {
        await _repo.setSetting('trakt:cache:show_progress:$sid', null);
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _postSeason(String title, int season,
      {required bool watched}) async {
    try {
      final ids = await idsFor(title, isShow: true);
      if (ids == null) return false;
      final ok = await _authPost(
        watched ? '$_api/sync/history' : '$_api/sync/history/remove',
        {
          'shows': [
            {
              'ids': ids,
              'seasons': [
                {'number': season}
              ],
            }
          ]
        },
      );
      if (!ok) return false;
      await _repo.setSetting('trakt:cache:watched:shows', null);
      // Drop the per-show progress snapshot too, or the season's episode checks
      // would keep reading the pre-toggle state for up to the 6h TTL.
      final sid = ids['trakt'] ?? ids['slug'];
      if (sid != null) {
        await _repo.setSetting('trakt:cache:show_progress:$sid', null);
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Session cache of title → Trakt ids so pause/resume/stop cycles don't
  /// re-hit the search endpoint every time.
  final _idsCache = <String, Map<String, dynamic>?>{};

  /// Real-time scrobbling per the Trakt protocol. [action] is start | pause |
  /// stop. Trakt records the exact progress: a `stop` below 80% is stored as
  /// a paused checkpoint (shows at that timestamp in continue watching); at or
  /// above 80% the play is scrobbled as watched. Shows require the episode's
  /// season+number. Never throws into playback.
  ///
  /// Nothing a `stop` or a `pause` carries is allowed to evaporate because the
  /// device was offline — which is the normal state for a downloaded episode
  /// watched on a plane, and a real risk for the periodic checkpoints a long
  /// film sends on a flaky link. A WATCHED play (>=80%) queues a history
  /// write; every other stop or pause queues a resume checkpoint, coalesced so
  /// an hour of checkpoints is one row, not thirty. Both replay on the next
  /// flush, so the session reaches Trakt — and every other device — the moment
  /// there's a network again.
  ///
  /// `start` stays fire-and-forget: replaying a stale "watching now" hours
  /// later would corrupt the user's live state.
  Future<void> scrobble(
    String action,
    String title, {
    bool isShow = false,
    int? season,
    int? episode,
    required double progressPct,
  }) async {
    if (!await isConnected()) return;
    // A show scrobble without an episode is meaningless to Trakt.
    if (isShow && (season == null || episode == null)) return;
    final isWatchedStop = action == 'stop' && progressPct >= 80;
    var sent = false;
    try {
      final key = '${isShow ? 's' : 'm'}:${title.toLowerCase()}';
      final ids = _idsCache.containsKey(key)
          ? _idsCache[key]
          : _idsCache[key] = await idsFor(title, isShow: isShow);
      if (ids != null) {
        final body = <String, dynamic>{
          'progress': progressPct.clamp(0, 100),
          if (!isShow) 'movie': {'ids': ids},
          if (isShow) 'show': {'ids': ids},
          if (isShow) 'episode': {'season': season, 'number': episode},
        };
        final status = await _authPostStatus('$_api/scrobble/$action', body);
        // 409 = Trakt already has this exact scrobble (a rewatch of the same
        // ending within its dedupe window) — the play IS recorded; queueing a
        // history add on top would double-count it.
        sent = status != null &&
            (status >= 200 && status < 300 || status == 409);
      }
    } catch (_) {/* fall through to the queue check */}
    if (action != 'stop' && action != 'pause') return;
    if (sent) {
      // Connectivity just proved itself — drain anything queued earlier.
      // This runs in BOTH experiences (classic + Aurora scrobble through
      // this same service), so queued events never sit forever.
      unawaited(flushOutbox());
      return;
    }
    if (isWatchedStop) {
      final op = {
        'op': 'history_add',
        'title': title,
        'isShow': isShow,
        'season': season,
        'episode': episode,
        'watched_at': DateTime.now().toUtc().toIso8601String(),
      };
      await _dropQueuedCheckpoints(op);
      await _enqueue(op);
    } else if (progressPct >= 1 && progressPct <= 95) {
      // Part-watched: a resume point, not a watch. Queued so an offline
      // session still lands in Continue Watching everywhere else. The bounds
      // match [savePlayback] — Trakt drops a checkpoint outside them anyway.
      await _enqueueCheckpoint({
        'op': 'progress',
        'title': title,
        'isShow': isShow,
        'season': season,
        'episode': episode,
        'progress': progressPct.clamp(0, 100),
        'at': DateTime.now().toUtc().toIso8601String(),
      });
    }
  }

  /// Resolve a title to its Trakt id node (contains imdb/tmdb/trakt ids).
  /// Public search endpoint — works with just the api key. Hits persist in
  /// the DB for 30 days: repeat scrobbles, watched-episode checks and season
  /// toggles for known titles cost ZERO search round-trips (misses are not
  /// cached — they may be transient). The TTL bounds the damage of a wrong
  /// first search hit for an ambiguous title: it self-corrects within a
  /// month rather than mis-attributing that title's activity forever.
  Future<Map<String, dynamic>?> idsFor(String title,
      {int? year, bool isShow = false}) async {
    final type = isShow ? 'show' : 'movie';
    final cacheKey =
        'trakt:cache:ids:$type:${title.trim().toLowerCase()}${year != null ? ':$year' : ''}';
    const ttlMs = 30 * 24 * 3600 * 1000;
    try {
      final cached = await _repo.getSetting(cacheKey);
      if (cached != null && cached.isNotEmpty) {
        final wrap = jsonDecode(cached);
        if (wrap is Map && wrap['v'] is Map) {
          final at = (wrap['at'] as num?)?.toInt() ?? 0;
          if (DateTime.now().millisecondsSinceEpoch - at < ttlMs) {
            return Map<String, dynamic>.from(wrap['v'] as Map);
          }
        }
      }
    } catch (_) {/* corrupt — refetch */}
    try {
      final search = await _dio.get('$_api/search/$type',
          queryParameters: {'query': title, if (year != null) 'years': '$year'},
          options: Options(headers: await _authHeaders()));
      final list =
          _json(search);
      if (list is! List || list.isEmpty) return null;
      final node = (list.first as Map)[type];
      if (node is! Map || node['ids'] is! Map) return null;
      final ids = Map<String, dynamic>.from(node['ids'] as Map);
      try {
        await _repo.setSetting(
            cacheKey,
            jsonEncode(
                {'at': DateTime.now().millisecondsSinceEpoch, 'v': ids}));
      } catch (_) {/* non-fatal */}
      return ids;
    } catch (_) {
      return null;
    }
  }

  /// Keep the Trakt watchlist in sync with the in-app "My List": add/remove a
  /// title (matched by name/year, like scrobbling). Never blocks the local
  /// favorite; a failed write is queued for the next flush.
  Future<void> setInWatchlist(String title,
      {int? year, bool isShow = false, required bool inList}) async {
    if (!await isConnected()) return;
    final ok =
        await _postWatchlist(title, year: year, isShow: isShow, inList: inList);
    if (!ok) {
      await _enqueue({
        'op': 'watchlist',
        'title': title,
        'year': year,
        'isShow': isShow,
        'inList': inList,
      });
    }
  }

  /// Raw watchlist write (also the outbox replay path — must not re-enqueue).
  Future<bool> _postWatchlist(String title,
      {int? year, bool isShow = false, required bool inList}) async {
    try {
      final ids = await idsFor(title, year: year, isShow: isShow);
      if (ids == null) return false;
      final type = isShow ? 'show' : 'movie';
      final ok = await _authPost(
          inList ? '$_api/sync/watchlist' : '$_api/sync/watchlist/remove', {
        '${type}s': [
          {'ids': ids}
        ]
      });
      if (!ok) return false;
      // The watchlist changed — drop its snapshot so the next read reflects it.
      await _repo.setSetting('trakt:cache:watchlist', null);
      return true;
    } catch (_) {
      return false;
    }
  }
}

class TraktDeviceCode {
  final String deviceCode;
  final String userCode;
  final String verificationUrl;
  final int intervalSecs;
  final int expiresInSecs;
  const TraktDeviceCode({
    required this.deviceCode,
    required this.userCode,
    required this.verificationUrl,
    required this.intervalSecs,
    required this.expiresInSecs,
  });
}

class TraktItem {
  final String title;
  final int? year;
  final String type; // movie | show

  /// When it was last watched, from the watched endpoints. 0 = not given.
  final int watchedAt;
  const TraktItem(
      {required this.title, this.year, required this.type, this.watchedAt = 0});
}

int _epochMs(Object? iso) =>
    DateTime.tryParse('${iso ?? ''}')?.millisecondsSinceEpoch ?? 0;

class TraktList {
  final String id;
  final String name;
  final int count;
  const TraktList({required this.id, required this.name, this.count = 0});
}

class TraktPlayback {
  final TraktItem item; // for shows, item.title is the SHOW title (type 'show')
  final double progress; // 0..1
  final int? season; // set for episode resume points
  final int? episode; // set for episode resume points
  final int pausedAt; // Trakt paused_at in ms since epoch (0 if unknown)

  /// Where the entry came from, when Trakt says. Trakt's own scrobbles carry
  /// no provider, but rows synced in by a streaming-service connection (the
  /// Netflix integration and friends) identify themselves — see
  /// [TraktService._sourceOf] for the keys we look at. null = "Trakt didn't
  /// tell us", which we treat as first-party.
  final String? source;

  const TraktPlayback({
    required this.item,
    required this.progress,
    this.season,
    this.episode,
    this.pausedAt = 0,
    this.source,
  });
  bool get isShow => item.type == 'show';

  /// True when this resume point was imported from an outside service rather
  /// than scrobbled by a player.
  bool get isExternal => source != null && source!.isNotEmpty;
}

/// One line of the Trakt connectivity sanity check.
class TraktCheck {
  final String name;
  final bool ok;
  final int? status;
  final int? count;
  final String? detail;
  const TraktCheck(this.name,
      {required this.ok, this.status, this.count, this.detail});
}

// ---- Providers -------------------------------------------------------------

final traktServiceProvider = FutureProvider<TraktService>((ref) async {
  final repo = await ref.watch(repositoryProvider.future);
  return TraktService(repo);
});

/// Connection state, refreshable after connect/disconnect.
final traktConnectedProvider = FutureProvider<bool>((ref) async {
  final svc = await ref.watch(traktServiceProvider.future);
  return svc.isConnected();
});

final traktUsernameProvider = FutureProvider<String?>((ref) async {
  final svc = await ref.watch(traktServiceProvider.future);
  return svc.username();
});

/// "Trakt refused the saved sign-in" — tokens are still here, but a refresh
/// came back no. Drives the reconnect prompt on the Trakt screen.
final traktNeedsReconnectProvider = FutureProvider<bool>((ref) async {
  final svc = await ref.watch(traktServiceProvider.future);
  return svc.needsReconnect();
});

final traktWatchlistProvider = FutureProvider<List<TraktItem>>((ref) async {
  final connected = await ref.watch(traktConnectedProvider.future);
  if (!connected) return [];
  final svc = await ref.watch(traktServiceProvider.future);
  return svc.watchlist();
});

final traktListsProvider = FutureProvider<List<TraktList>>((ref) async {
  final connected = await ref.watch(traktConnectedProvider.future);
  if (!connected) return [];
  final svc = await ref.watch(traktServiceProvider.future);
  return svc.lists();
});

final traktListItemsProvider =
    FutureProvider.family<List<TraktItem>, String>((ref, listId) async {
  final svc = await ref.watch(traktServiceProvider.future);
  return svc.listItems(listId);
});


/// compute() target for [TraktService.refreshHomeSnapshots]: decode the
/// fresh payload, byte-compare against the old snapshot, and re-encode the
/// stored envelope — all off the UI isolate.
({String stored, bool same}) _packSnapshot(
    ({String raw, String? old, int at}) args) {
  final data = jsonDecode(args.raw);
  final fresh = jsonEncode(data);
  var same = false;
  if (args.old != null && args.old!.isNotEmpty) {
    try {
      same = jsonEncode((jsonDecode(args.old!) as Map)['v']) == fresh;
    } catch (_) {/* corrupt old snapshot — treat as changed */}
  }
  return (stored: jsonEncode({'at': args.at, 'v': data}), same: same);
}
