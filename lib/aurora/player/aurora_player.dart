import 'dart:async';

import 'package:flutter/foundation.dart'
    show ValueListenable, defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:screen_brightness/screen_brightness.dart';

import '../../data/models/models.dart';
import '../../data/sources/opensubtitles_service.dart';
import '../../data/sources/realdebrid_service.dart';
import '../../data/sources/tmdb_service.dart';
import '../../data/sources/trakt_service.dart';
import '../../state/archive.dart';
import '../../state/connectivity.dart';
import '../../state/live_quality.dart';
import '../../state/downloads.dart';
import '../../state/playback_engine.dart';
import '../../state/providers.dart';
import '../../state/sync_providers.dart';
import '../../state/scrub_thumbs.dart';
import '../../platform/app_storage.dart';
import '../../platform/desktop_window.dart';
import '../../shared/device_class.dart';
import '../../shared/episode_label.dart';
import '../../shared/title_utils.dart';
import '../aurora_focus.dart';
import '../aurora_theme.dart';
import '../widgets/aurora_badges.dart';
import '../widgets/aurora_buttons.dart';
import '../widgets/aurora_image.dart';
import '../widgets/aurora_panel.dart';
import '../widgets/aurora_source_sheet.dart';

/// Structured identity of what's playing (for scrobbling + Real-Debrid switch).
/// [episodes] holds (season, episode) per queue index for series; [iptvUrl] is
/// the library's IPTV stream for the current title so the in-player source
/// switch can always offer "Play on IPTV" even when we started on Debrid.
class AuroraPlayContext {
  const AuroraPlayContext({
    required this.title,
    this.isShow = false,
    this.episodes,
    this.overviews,
    this.iptvUrl,
    this.rememberedUrl = false,
  });
  final String title;
  final bool isShow;
  final List<(int, int)>? episodes;

  /// Short synopsis per queue index (aligned with [episodes]) — shown in the
  /// player's Episodes panel so the user can tell where they are in a season.
  final List<String?>? overviews;
  final String? iptvUrl;

  /// True when the starting url is a REMEMBERED last-played link (skipped the
  /// scrape). If it fails to open — the link can expire — the player drops the
  /// memory, resolves fresh once, and retries instead of showing an error.
  final bool rememberedUrl;
}

/// The name to show for an episode: TMDB's when it has one, else whatever can be
/// salvaged from the source's own [raw] name. Null when neither knows it.
///
/// The queue spans every season, but the series screen has only fetched TMDB
/// names for the seasons it displayed, so a binge that crosses into the next
/// season needs the lookup here. It is DB-cached, and never blocks playback:
/// until it answers (or if it can't, offline) the source's name stands.
String? _watchEpisodeName(WidgetRef ref,
    {required String showTitle,
    required int season,
    required int episode,
    required String raw}) {
  final show = cleanTitle(showTitle).title;
  final meta = ref
      .watch(tmdbSeasonProvider((title: show, season: season)))
      .valueOrNull?[episode];
  return (meta == null ? null : episodeName(meta.name, episode: episode)) ??
      episodeName(raw, episode: episode, showTitle: show);
}

enum _Panel { none, queue, audio, subtitles }

/// Aurora's full-screen player. The playback core is a straight port of the
/// battle-tested 1.0 pipeline — the app-lifetime libmpv engine, verified stop,
/// live reconnect with backoff, 5s progress persistence, Trakt scrobbling,
/// English-audio auto-pick, background scrub previews — under a new, simpler
/// control surface:
///
/// - an always-visible progress bar pinned to the bottom
/// - Space / OK toggles play; ◀ ▶ seek ±30s straight away (no "enter scrub"
///   step); a brief frame preview shows where you're landing
/// - next-episode countdown card in the final 45s
/// - fit/fill aspect + 1x/1.5x/2x/0.5x speed
/// - live TV: channel banner with EPG now/next, CH±/▲▼ zapping, number entry
class AuroraPlayerScreen extends ConsumerStatefulWidget {
  const AuroraPlayerScreen({
    super.key,
    required this.item,
    this.queue,
    this.startIndex = 0,
    this.playContext,
    this.resumeFraction,
  });

  final StreamItem item;
  final List<StreamItem>? queue;
  final int startIndex;
  final AuroraPlayContext? playContext;

  /// Explicit resume point (0 = force from beginning). Null lets Trakt's
  /// cross-device resume decide.
  final double? resumeFraction;

  @override
  ConsumerState<AuroraPlayerScreen> createState() => _AuroraPlayerScreenState();
}

class _AuroraPlayerScreenState extends ConsumerState<AuroraPlayerScreen>
    with WidgetsBindingObserver {
  Player get _player => PlaybackEngine.instance.player;
  VideoController get _controller => PlaybackEngine.instance.controller;

  /// Event ownership: the shared player emits to every mounted player screen;
  /// only the newest may react, or a buried screen writes the wrong progress.
  static _AuroraPlayerScreenState? _active;
  bool get _ownsPlayback => _active == this;

  late final List<StreamItem> _queue =
      widget.queue == null || widget.queue!.isEmpty
          ? [widget.item]
          : widget.queue!;
  late int _index = widget.startIndex.clamp(0, _queue.length - 1);
  StreamItem get _current => _liveVariant[_index] ?? _queue[_index];
  bool get _isLive => _current.kind == StreamKind.live;
  bool get _hasQueue => _queue.length > 1;

  static const _seekStep = 30; // seconds — ◀ ▶ and the skip buttons

  String? _error;
  bool _sought = false;
  bool _reconnecting = false;
  int _liveRetries = 0;
  double? _resume;
  bool _forceFromStart = false;
  int _lastPosMs = 0;
  int _lastDurMs = 0;

  bool _buffering = true;
  bool _playing = true;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Duration _buffered = Duration.zero;
  final List<StreamSubscription<dynamic>> _subs = [];

  bool _controlsVisible = true;

  /// Is the chrome subtree still in the tree? Follows [_controlsVisible] up
  /// immediately and down only once the fade has finished.
  ///
  /// Position events rebuild this screen once a second for the whole length
  /// of a film, and that rebuild used to reach the entire control layer even
  /// while it was faded fully out — a screen's worth of widgets built and
  /// laid out every second to paint nothing. Dropping it once it is invisible
  /// costs nothing visually (opacity is already 0) and hands the second back
  /// to the decoder.
  bool _chromeMounted = true;
  _Panel _panel = _Panel.none;
  Timer? _hideTimer;
  double _rate = 1.0;
  bool _fill = false; // false = fit (contain), true = fill (cover)
  bool _fetchingSubs = false; // OpenSubtitles online fetch in flight

  /// The subtitle track the panel should show a tick against.
  ///
  /// Deliberately ours, not `_player.state.track.subtitle`. media_kit only
  /// writes that field from an explicit `setSubtitleTrack()` call — mpv's own
  /// track-list observer updates the track *list* and never reflects the sid
  /// mpv selected back into it — so when mpv auto-picks a default or forced
  /// track the field sits at `SubtitleTrack.auto()` and every row in the panel
  /// compares false. Subtitles visibly on, nothing ticked. It also could not
  /// represent an OpenSubtitles fetch, whose SubtitleTrack.data carries the
  /// whole SRT as its id and matches no row in the list.
  SubtitleTrack? _subtitleChoice;

  /// True when [t] is what is currently showing.
  bool _isActiveSub(SubtitleTrack t) => _subtitleChoice == t;

  /// Select a subtitle track and remember it. Every path that changes
  /// subtitles goes through here so the panel can never drift out of step.
  Future<void> _chooseSubtitle(SubtitleTrack t) async {
    await _player.setSubtitleTrack(t);
    if (mounted) setState(() => _subtitleChoice = t);
  }

  // Brief seek preview (position bubble) shown for ~1.1s after a ◀ ▶ seek.
  Duration? _previewPos;
  Timer? _previewTimer;

  // YouTube-style ±30s directional flash that fades in/out on a keyboard seek.
  int _seekFlashDir = 0; // -1 back, +1 forward
  bool _seekFlashOn = false;
  Timer? _seekFlashTimer;

  // Live number entry.
  String _digits = '';
  Timer? _digitTimer;

  // ---- Mobile-only: brightness control + screen lock (Netflix-style) ------
  /// Touch phone/tablet layout: the only place the brightness rail and lock
  /// live.
  ///
  /// This asks the PLATFORM what kind of device this is, because no measurement
  /// of the screen can tell you. The previous test — Android or iOS, with a
  /// shortest side under 760 — is true on every television: a 1080p TV at
  /// density 2.0 reports 960x540dp, and 540 is phone-shaped by any width rule.
  /// That is how a lock button and a brightness rail, neither of which a remote
  /// can even reach, ended up on the TV. See [DeviceClass].
  bool _phoneUi(BuildContext context) => DeviceClass.isHandheld;

  /// Notifier, not setState: a drag fires dozens of updates a second and only
  /// the rail may rebuild — never the whole player Stack.
  final ValueNotifier<double> _brightness = ValueNotifier(1.0);
  bool _brightnessTouched = false; // reset app brightness on exit only if set
  bool _locked = false;
  bool _unlockHintOn = false;
  Timer? _unlockHintTimer;

  /// Latest level the finger has asked for, and whether a platform write is
  /// already in flight. A drag emits dozens of values a second and each write
  /// is an async channel round trip: awaiting them in order builds a queue
  /// that finishes long after the finger stopped, which is what made the
  /// screen lag behind the rail. Only ever ONE write is outstanding, and it
  /// always carries the newest value — every superseded value is dropped.
  double? _brightnessPending;
  bool _brightnessWriting = false;

  Future<void> _setBrightness(double v) async {
    final nv = v.clamp(0.0, 1.0);
    _brightness.value = nv; // the rail tracks the finger with zero latency
    _brightnessTouched = true;
    _brightnessPending = nv;
    if (_brightnessWriting) return; // the in-flight write will pick this up
    _brightnessWriting = true;
    try {
      while (_brightnessPending != null) {
        final next = _brightnessPending!;
        _brightnessPending = null;
        await ScreenBrightness.instance.setApplicationScreenBrightness(next);
      }
    } catch (_) {/* platform without brightness control */} finally {
      _brightnessWriting = false;
    }
  }

  void _lockScreen() {
    _hideTimer?.cancel();
    setState(() {
      _locked = true;
      _panel = _Panel.none;
      _controlsVisible = false;
    });
    _pokeUnlockHint();
  }

  void _unlock() {
    setState(() => _locked = false);
    _unlockHintTimer?.cancel();
    _unlockHintOn = false;
    _showControls(focusFirst: false);
  }

  /// While locked, any tap/key briefly reveals the unlock pill — everything
  /// else is ignored, exactly like Netflix's lock.
  void _pokeUnlockHint() {
    setState(() => _unlockHintOn = true);
    _unlockHintTimer?.cancel();
    _unlockHintTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _unlockHintOn = false);
    });
  }

  // Live auto quality fallback — a fixed-bitrate feed on a connection slower
  // than its bitrate stalls forever, so on sustained stalling we swap to a
  // lower-quality variant of the same channel from the playlist (if one
  // exists). Sticky per queue index for the session.
  final Map<int, StreamItem> _liveVariant = {};
  final List<DateTime> _liveStallStarts = [];
  final Set<String> _noVariantFor = {}; // base names with nothing lighter
  bool _livePlayedOnce = false;
  bool _downgrading = false;
  Timer? _longStallTimer;
  String? _qualityNotice;
  Timer? _qualityNoticeTimer;

  /// Windows: full screen was entered from this player, so leaving the player
  /// gives the window back. Full screen entered elsewhere (F11 while browsing)
  /// is the user's standing choice and is left alone.
  final bool _wasFullscreen = DesktopWindow.fullscreen.value;
  DateTime? _lastTapAt;

  void _onVideoTap() {
    if (_locked) {
      _pokeUnlockHint();
      return;
    }
    // Double-click = full screen, detected by hand: a GestureDetector
    // onDoubleTap would delay every single tap by 300 ms.
    if (DesktopWindow.canFullscreen) {
      final now = DateTime.now();
      final last = _lastTapAt;
      if (last != null && now.difference(last).inMilliseconds < 300) {
        _lastTapAt = null;
        DesktopWindow.toggle();
        return;
      }
      _lastTapAt = now;
    }
    _controlsVisible ? _hideControls() : _showControls();
  }

  final FocusNode _rootFocus = FocusNode(debugLabel: 'aurora-player-root');
  final FocusNode _playFocus = FocusNode(debugLabel: 'aurora-player-play');

  static final _wakeKeys = <LogicalKeyboardKey>{
    LogicalKeyboardKey.arrowUp,
    LogicalKeyboardKey.arrowDown,
    LogicalKeyboardKey.arrowLeft,
    LogicalKeyboardKey.arrowRight,
    LogicalKeyboardKey.select,
    LogicalKeyboardKey.enter,
    LogicalKeyboardKey.space,
    LogicalKeyboardKey.gameButtonA,
  };

  static final _digitKeys = <LogicalKeyboardKey, String>{
    LogicalKeyboardKey.digit0: '0',
    LogicalKeyboardKey.digit1: '1',
    LogicalKeyboardKey.digit2: '2',
    LogicalKeyboardKey.digit3: '3',
    LogicalKeyboardKey.digit4: '4',
    LogicalKeyboardKey.digit5: '5',
    LogicalKeyboardKey.digit6: '6',
    LogicalKeyboardKey.digit7: '7',
    LogicalKeyboardKey.digit8: '8',
    LogicalKeyboardKey.digit9: '9',
    LogicalKeyboardKey.numpad0: '0',
    LogicalKeyboardKey.numpad1: '1',
    LogicalKeyboardKey.numpad2: '2',
    LogicalKeyboardKey.numpad3: '3',
    LogicalKeyboardKey.numpad4: '4',
    LogicalKeyboardKey.numpad5: '5',
    LogicalKeyboardKey.numpad6: '6',
    LogicalKeyboardKey.numpad7: '7',
    LogicalKeyboardKey.numpad8: '8',
    LogicalKeyboardKey.numpad9: '9',
  };

  @override
  void initState() {
    super.initState();
    _active = this;
    // Seek-preview thumbnails are OFF unless the user opted in — they spin up a
    // second decoder and hurt playback on weak boxes.
    ref.read(seekPreviewsProvider.future).then((v) {
      if (mounted) _seekPreviews = v;
    }).catchError((Object _) {});
    _subs.add(_player.stream.position.listen(_onPosition));
    _subs.add(_player.stream.completed.listen(_onCompleted));
    _subs.add(_player.stream.buffering.listen((b) {
      if (mounted) setState(() => _buffering = b);
      _onLiveBuffering(b);
    }));
    _subs.add(_player.stream.playing.listen((p) {
      if (mounted) setState(() => _playing = p);
    }));
    _subs.add(_player.stream.duration.listen((d) {
      if (mounted) setState(() => _duration = d);
    }));
    _subs.add(_player.stream.buffer.listen((b) {
      // Once per second of buffer, for the same reason as [_onPosition]: this
      // fires many times a second while a stream fills, and each setState
      // rebuilds the whole player over the video.
      if (!mounted || b.inSeconds == _buffered.inSeconds) return;
      setState(() => _buffered = b);
    }));
    _subs.add(_player.stream.tracks.listen((t) {
      _maybePickEnglishAudio(t.audio);
      _maybePickEnglishSubtitle(t.subtitle);
    }));
    // Without this the tick never moves: the panel is normally opened while
    // PAUSED, and the only thing rebuilding the player was the once-a-second
    // position tick, which does not fire when paused.
    _subs.add(_player.stream.track.listen((t) {
      if (!mounted) return;
      setState(() => _subtitleChoice = t.subtitle);
    }));
    _subs.add(_player.stream.error.listen(_onPlayerError));
    if (widget.playContext?.rememberedUrl ?? false) {
      _usedRemembered.add(widget.startIndex);
    }
    // The app going out of sight is the last moment a doomed process reliably
    // gets — on a TV, usually the screensaver starting.
    WidgetsBinding.instance.addObserver(this);
    _init();
    _resetHideTimer();
    // Seed the brightness rail with the device's current level (phones only —
    // harmless no-op elsewhere, the rail simply never shows).
    if (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS) {
      // Turn the plugin's animation OFF first. It defaults to ON, and "on"
      // means every set ramps to the target over a FULL SECOND in ~1% steps
      // driven off a background operation queue. Under a drag that reads as
      // brightness arriving in lumps, a beat behind the finger — the control
      // centre feel needs the value applied the instant it is asked for.
      ScreenBrightness.instance.setAnimate(false).catchError((_) {});
      ScreenBrightness.instance.application.then((v) {
        if (mounted) _brightness.value = v.clamp(0.0, 1.0);
      }).catchError((_) {});
    }
  }

  bool _autoAudioPicked = false;
  bool _autoSubPicked = false;
  bool _autoSubsFetched = false; // one online lookup per episode, max
  Timer? _autoSubsTimer;

  /// English subtitles by default, even when the file ships none: give the
  /// embedded tracks ~6s to appear and be auto-picked; if none were, quietly
  /// fetch the best English SRT from OpenSubtitles and attach it. Silent on
  /// failure — never interrupts playback.
  void _scheduleAutoSubs() {
    _autoSubsTimer?.cancel();
    if (_isLive) return;
    final at = _index;
    _autoSubsTimer = Timer(const Duration(seconds: 6), () {
      if (!mounted || !_ownsPlayback || _index != at) return;
      if (_autoSubPicked || _autoSubsFetched || _fetchingSubs) return;
      _autoSubsFetched = true;
      unawaited(_autoFetchOnlineSubs());
    });
  }

  Future<void> _autoFetchOnlineSubs() async {
    try {
      final (title, isShow, season, episode) = _scrobbleIdentity();
      final imdb = await imdbIdForTitle(ref, title, isShow: isShow);
      if (imdb == null) return;
      final srt = await OpenSubtitlesService()
          .englishSrt(imdb, season: season, episode: episode);
      if (srt == null || !mounted || !_ownsPlayback) return;
      if (_autoSubPicked) return; // an embedded track appeared meanwhile
      await _chooseSubtitle(
          SubtitleTrack.data(srt, title: 'English (online)', language: 'en'));
    } catch (_) {/* quiet — the manual Subtitles panel still exists */}
  }

  void _maybePickEnglishAudio(List<AudioTrack> tracks) {
    if (!_ownsPlayback || _autoAudioPicked || _isLive) return;
    final en = tracks.firstWhere(
      (t) =>
          t != AudioTrack.no() &&
          t != AudioTrack.auto() &&
          (t.language ?? '').toLowerCase().startsWith('en'),
      orElse: () => AudioTrack.no(),
    );
    if (en != AudioTrack.no()) {
      _autoAudioPicked = true;
      _player.setAudioTrack(en);
    }
  }

  /// Turn on an embedded English subtitle track by default when one is present
  /// (matched by language code or a title like "English"). One-shot per title;
  /// the user can still change or turn subs off from the Subtitles panel.
  void _maybePickEnglishSubtitle(List<SubtitleTrack> tracks) {
    if (!_ownsPlayback || _autoSubPicked || _isLive) return;
    bool isEnglish(SubtitleTrack t) {
      final lang = (t.language ?? '').toLowerCase();
      final title = (t.title ?? '').toLowerCase();
      return lang.startsWith('en') || title.contains('english');
    }

    final en = tracks.firstWhere(
      (t) =>
          t != SubtitleTrack.no() && t != SubtitleTrack.auto() && isEnglish(t),
      orElse: () => SubtitleTrack.no(),
    );
    if (en != SubtitleTrack.no()) {
      _autoSubPicked = true;
      unawaited(_chooseSubtitle(en));
    }
  }

  Future<void> _init() async {
    await _configureMpv();
    await PlaybackEngine.instance.restoreVolume();
    await _openAt(_index);
  }

  /// Tune libmpv for flaky/slow IPTV networks — identical to the proven 1.0
  /// configuration (big caches, safe hwdec, FFmpeg auto-reconnect).
  Future<void> _configureMpv() async {
    final p = _player.platform;
    if (p is! NativePlayer) return;
    Future<void> set(String k, String v) async {
      try {
        await p.setProperty(k, v);
      } catch (_) {/* property may not exist on this build */}
    }

    await set('hwdec', 'auto-safe');
    await set('cache', 'yes');
    await set('demuxer-max-bytes', '${96 * 1024 * 1024}');
    await set('demuxer-max-back-bytes', '${48 * 1024 * 1024}');
    await set('network-timeout', '60');
    await set('stream-lavf-o',
        'reconnect=1,reconnect_streamed=1,reconnect_delay_max=10,reconnect_on_network_error=1');

    if (_isLive) {
      // Live: lock onto the stream sooner. IPTV is simple MPEG-TS, so a shorter
      // analyze window + smaller probe finds the tracks quickly instead of
      // waiting out ffmpeg's ~5s/5MB defaults — and start playing on the first
      // frame rather than filling the whole cache first. Decode quality is
      // untouched (same bitrate/resolution/codec); this only affects how fast
      // playback *begins*, while the cache keeps it smooth after.
      await set('cache-secs', '30');
      await set('demuxer-readahead-secs', '20');
      await set('demuxer-lavf-analyzeduration', '2');
      await set('demuxer-lavf-probesize', '2500000'); // ~2.5 MB
      await set('cache-pause-initial', 'no');
    } else {
      // VOD/debrid: the same fast-start treatment live already had — these
      // files previously waited out ffmpeg's full ~5s/5MB probe and mpv's
      // initial cache fill before first frame. A slightly larger probe than
      // live (MKV headers are heavier than MPEG-TS), start on the first
      // frame, and a DEEPER readahead so average connections build a big
      // safety buffer while watching.
      await set('cache-secs', '60');
      await set('demuxer-readahead-secs', '45');
      await set('demuxer-lavf-analyzeduration', '2');
      await set('demuxer-lavf-probesize', '5000000'); // ~5 MB
      await set('cache-pause-initial', 'no');
    }
  }

  /// Per-queue-index URL overrides from the in-player source switch.
  final Map<int, String> _urlOverrides = {};

  /// Indices playing a REMEMBERED link (stored last-played choice) — eligible
  /// for the drop-memory-and-resolve-fresh recovery when the link is dead.
  final Set<int> _usedRemembered = {};

  /// Indices that already did the one-shot fresh re-resolve (no retry loops).
  final Set<int> _freshRetried = {};

  /// Release label of the stream currently playing — handed to the resolver
  /// for the NEXT episode so a binge keeps the same release team, service and
  /// encode instead of changing look and loudness between episodes. Null until
  /// something debrid-resolved has actually played.
  String? _preferLabel;
  bool _recovering = false;

  /// Stable stream_choice key for queue index [i]: episodeKey for an
  /// identified episode, movieProgressKey for a movie, null otherwise.
  /// True when the bytes on screen are coming off this device rather than a
  /// network source. Cheap and honest: whatever url was actually handed to
  /// libmpv, not what we intended to play.
  bool get _playingLocalFile =>
      isLocalMediaPath(_urlOverrides[_index] ?? _current.url);

  String? _choiceKeyAt(int i) {
    if (i < 0 || i >= _queue.length) return null;
    final ctx = widget.playContext;
    final item = _queue[i];
    if (item.kind == StreamKind.live) return null;
    final isShow = ctx?.isShow ?? item.kind == StreamKind.series;
    final raw = ctx?.title ?? item.name;
    final title = cleanTitle(raw).title;
    if (!isShow) return movieProgressKey(title);
    (int, int)? se;
    if (ctx?.episodes != null && i < ctx!.episodes!.length) {
      se = ctx.episodes![i];
    } else {
      final m = RegExp(r'^S(\d+)E(\d+)').firstMatch(item.name);
      final s = int.tryParse(m?.group(1) ?? '');
      final e = int.tryParse(m?.group(2) ?? '');
      if (s != null && e != null) se = (s, e);
    }
    if (se == null) return null;
    return episodeKey(title, se.$1, se.$2);
  }

  /// Remember [url] as the link to replay for index [i] next time.
  void _persistChoice(int i, String url, {String? label, String? quality}) {
    final key = _choiceKeyAt(i);
    if (key == null || url.isEmpty) return;
    final repo = ref.read(repositoryProvider).valueOrNull;
    unawaited(
        repo?.db.saveStreamChoice(key, url, label: label, quality: quality));
  }

  /// One-shot fresh debrid resolve for the current index — the repair path
  /// when a remembered link turns out to be dead. Persists the new pick.
  Future<bool> _reresolveFresh() async {
    try {
      if (!await ref.read(rdEnabledProvider.future)) return false;
      final (title, isShow, season, episode) = _scrobbleIdentity();
      final imdb = await imdbIdForTitle(ref, title, isShow: isShow);
      if (imdb == null) return false;
      final svc = await ref.read(realDebridServiceProvider.future);
      final best = await svc
          .bestStream(imdb,
              season: isShow ? season : null,
              episode: isShow ? episode : null,
              preferLike: _preferLabel)
          .timeout(const Duration(seconds: 15));
      if (best == null || !mounted) return false;
      _urlOverrides[_index] = best.url;
      _preferLabel = best.label;
      _usedRemembered.remove(_index);
      _persistChoice(_index, best.url,
          label: best.label, quality: best.quality);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// A dead link surfaced from mpv mid-load (open() itself rarely throws for
  /// HTTP failures — they arrive as error events). If we were replaying a
  /// remembered link, silently swap to a fresh resolve and keep going.
  void _onPlayerError(String message) {
    if (!_ownsPlayback || !mounted || _isLive) return;
    if (_recovering || _freshRetried.contains(_index)) return;
    if (!_usedRemembered.contains(_index)) return;
    _recovering = true;
    _freshRetried.add(_index);
    final key = _choiceKeyAt(_index);
    if (key != null) {
      unawaited(
          ref.read(repositoryProvider).valueOrNull?.db.deleteStreamChoice(key));
    }
    () async {
      try {
        if (await _reresolveFresh() && mounted) {
          await _load();
        }
      } finally {
        _recovering = false;
      }
    }();
  }

  Future<void> _openAt(int i) async {
    _livePlayedOnce = false;
    _liveStallStarts.clear();
    _longStallTimer?.cancel();
    // Episode change: re-read the tiny per-episode progress table so the
    // Episodes panel's watched/season checks include what just finished.
    ref.invalidate(episodeProgressProvider);
    setState(() {
      _index = i.clamp(0, _queue.length - 1);
      _error = null;
      _reconnecting = false;
      _liveRetries = 0;
      _sought = false;
      _resume = null;
      _forceFromStart = false;
      _lastPosMs = 0;
      _lastDurMs = 0;
      _autoAudioPicked = false;
      _autoSubPicked = false;
      _autoSubsFetched = false;
      _prefetchedNext = false;
      _thumbsScheduled = false;
      _buffered = Duration.zero;
      _position = Duration.zero;
      _duration = Duration.zero;
      _previewPos = null;
    });
    // Series episodes prefer a smart Real-Debrid stream by default (like
    // movies) — resolved per episode so skips get it too, capped so a slow
    // lookup falls back to the IPTV episode url quickly.
    await _maybeResolveDebrid();
    await _load();
    _restartCheckpointClock();
    if (_rate != 1.0) {
      if (mounted) setState(() => _rate = 1.0);
      unawaited(_player.setRate(1.0));
    }
  }

  Future<void> _maybeResolveDebrid() async {
    final ctx = widget.playContext;
    if (_isLive) return;
    // A finished download beats every network source — it plays with no
    // network at all, which is the whole point of having it. Checked for
    // movies AND episodes (the guards below narrow to episodes only).
    final dlKey = _choiceKeyAt(_index);
    if (dlKey != null && !_urlOverrides.containsKey(_index)) {
      try {
        final path = await ref
            .read(downloadManagerProvider.notifier)
            .playablePath(dlKey);
        if (path != null) {
          _urlOverrides[_index] = path;
          return;
        }
      } catch (_) {/* downloads unavailable — stream as normal */}
    }
    if (ctx?.episodes == null) return; // only series episodes below
    if (_urlOverrides.containsKey(_index)) return; // already chosen a source
    // The link that played this episode LAST time plays again instantly — no
    // imdb lookup, no scrape, no 8s stall. Dead links self-repair via
    // [_onPlayerError]'s drop-and-resolve-fresh path.
    final key = _choiceKeyAt(_index);
    if (key != null) {
      try {
        final repo = await ref.read(repositoryProvider.future);
        final choice = await repo.db.getStreamChoice(key);
        if (choice != null && choice.url.isNotEmpty) {
          _urlOverrides[_index] = choice.url;
          _usedRemembered.add(_index);
          _preferLabel = choice.label ?? _preferLabel;
          return;
        }
      } catch (_) {/* fall through to a fresh resolve */}
    }
    // Nothing remembered for THIS episode, so take the shape of the one
    // before it: opening a show on episode five should still inherit what
    // episode four actually played last night, not start from scratch.
    await _seedPreferredRelease();
    bool rdOn;
    try {
      rdOn = await ref.read(rdEnabledProvider.future);
    } catch (_) {
      return;
    }
    if (!rdOn) return;
    final se = _index < ctx!.episodes!.length ? ctx.episodes![_index] : null;
    if (se == null) return;
    try {
      final imdb = await imdbIdForTitle(ref, ctx.title, isShow: true);
      if (imdb == null) return;
      final svc = await ref.read(realDebridServiceProvider.future);
      final best = await svc
          .bestStream(imdb,
              season: se.$1, episode: se.$2, preferLike: _preferLabel)
          .timeout(const Duration(seconds: 8));
      if (best != null && mounted) {
        _urlOverrides[_index] = best.url;
        _preferLabel = best.label;
        _persistChoice(_index, best.url,
            label: best.label, quality: best.quality);
      }
    } catch (_) {/* fall back to the IPTV episode url */}
  }

  /// Adopt the previous episode's release as the preference, when this player
  /// has not resolved one of its own yet.
  Future<void> _seedPreferredRelease() async {
    if (_preferLabel != null || _index <= 0) return;
    final prev = _choiceKeyAt(_index - 1);
    if (prev == null) return;
    try {
      final repo = await ref.read(repositoryProvider.future);
      final choice = await repo.db.getStreamChoice(prev);
      final label = choice?.label;
      if (label != null && label.isNotEmpty) _preferLabel = label;
    } catch (_) {/* no preference is a fine preference */}
  }

  /// Resolve the NEXT episode's stream ahead of time (remembered link first,
  /// fresh scrape otherwise) so the episode-to-episode transition is instant.
  Future<void> _prefetchNextEpisode() async {
    final next = _index + 1;
    final ctx = widget.playContext;
    if (_isLive || ctx?.episodes == null || next >= _queue.length) return;
    if (_urlOverrides.containsKey(next)) return;
    try {
      final repo = ref.read(repositoryProvider).valueOrNull;
      final key = _choiceKeyAt(next);
      if (key != null) {
        final choice = await repo?.db.getStreamChoice(key);
        if (choice != null && choice.url.isNotEmpty) {
          _urlOverrides[next] = choice.url;
          _usedRemembered.add(next);
          return;
        }
      }
      if (!await ref.read(rdEnabledProvider.future)) return;
      final se = next < ctx!.episodes!.length ? ctx.episodes![next] : null;
      if (se == null) return;
      final imdb = await imdbIdForTitle(ref, ctx.title, isShow: true);
      if (imdb == null) return;
      final svc = await ref.read(realDebridServiceProvider.future);
      final best = await svc
          .bestStream(imdb,
              season: se.$1, episode: se.$2, preferLike: _preferLabel)
          .timeout(const Duration(seconds: 15));
      if (best == null || !mounted) return;
      _urlOverrides[next] = best.url;
      _persistChoice(next, best.url, label: best.label, quality: best.quality);
    } catch (_) {/* the next episode resolves on open, as before */}
  }

  Future<void> _load() async {
    try {
      await _player.open(Media(_urlOverrides[_index] ?? _current.url),
          play: true);
    } catch (e) {
      if (_isLive) {
        _scheduleLiveReconnect();
        return;
      }
      // A remembered link may have expired since it was stored — drop the
      // memory, resolve fresh ONCE, and retry before surfacing an error.
      if (_usedRemembered.contains(_index) && !_freshRetried.contains(_index)) {
        _freshRetried.add(_index);
        final key = _choiceKeyAt(_index);
        if (key != null) {
          unawaited(ref
              .read(repositoryProvider)
              .valueOrNull
              ?.db
              .deleteStreamChoice(key));
        }
        if (await _reresolveFresh()) return _load();
      }
      if (mounted) setState(() => _error = '$e');
      return;
    }
    if (mounted) setState(() => _reconnecting = false);
    _liveRetries = 0;
    if (_isLive) return;
    _scrobble('start');
    _scheduleAutoSubs();
    final requested = widget.resumeFraction;
    if (requested != null && _index == widget.startIndex) {
      if (requested <= 0.005) {
        _forceFromStart = true;
      } else {
        _resume = requested;
      }
      return;
    }
    // Local resume first (works offline, no Trakt needed) — per-episode key
    // for shows, title key for movies without a library stream row.
    final localKey = _episodeKey() ??
        (_current.kind != StreamKind.series && _current.id == null
            ? movieProgressKey(cleanTitle(_current.name).title)
            : null);
    if (localKey != null) {
      final all = await ref
          .read(repositoryProvider)
          .valueOrNull
          ?.db
          .episodeProgressAll();
      final ep = all?[localKey];
      if (ep != null && ep.fraction > 0.02 && ep.fraction < 0.97) {
        _resume = ep.fraction;
        return;
      }
    }
    // Cross-device fallback — served from the CACHED Trakt playback snapshot
    // (refreshed at app open + after every stop scrobble), so this no longer
    // fires a blocking HTTP call in the middle of playback start.
    final svc = ref.read(traktServiceProvider).valueOrNull;
    _resume = await svc?.resumeProgress(_current.name,
        isShow: _current.kind == StreamKind.series);
  }

  void _onCompleted(bool done) {
    if (!done || !mounted || !_ownsPlayback) return;
    if (_isLive) {
      _scheduleLiveReconnect();
    } else if (_index < _queue.length - 1) {
      _skip(1);
    }
  }

  void _scheduleLiveReconnect() {
    if (_reconnecting || !mounted) return;
    setState(() {
      _reconnecting = true;
      _liveRetries++;
    });
    final secs = (2 * _liveRetries).clamp(2, 10);
    Future.delayed(Duration(seconds: secs), () async {
      if (!mounted) return;
      _reconnecting = false;
      await _load();
    });
  }

  // ---- Live auto quality fallback ------------------------------------------

  /// A live feed is one fixed bitrate — when the connection is slower than
  /// that bitrate, mpv stalls over and over no matter how big the cache is.
  /// Watch for the pattern (3 stalls inside 60s of playback, or one stall
  /// lasting 10s+) and fall back to a lower-quality variant of the channel.
  void _onLiveBuffering(bool buffering) {
    if (!_ownsPlayback || !_isLive || _reconnecting || _error != null) return;
    if (!buffering) {
      _livePlayedOnce = true;
      _longStallTimer?.cancel();
      return;
    }
    if (!_livePlayedOnce) return; // initial spin-up, not a mid-play stall
    final now = DateTime.now();
    _liveStallStarts
      ..add(now)
      ..removeWhere((t) => now.difference(t) > const Duration(seconds: 60));
    _longStallTimer?.cancel();
    _longStallTimer =
        Timer(const Duration(seconds: 10), _maybeDowngradeLiveQuality);
    if (_liveStallStarts.length >= 3) _maybeDowngradeLiveQuality();
  }

  Future<void> _maybeDowngradeLiveQuality() async {
    if (_downgrading || !mounted || !_ownsPlayback || !_isLive) return;
    final cur = _current;
    final base = liveBaseName(cur.name);
    if (base.isEmpty || _noVariantFor.contains(base)) return;
    _downgrading = true;
    try {
      final repo = ref.read(repositoryProvider).valueOrNull;
      if (repo == null) return;
      // All same-name channels in the playlist — the quality variants.
      final siblings = await repo.db.search(
        playlistId: cur.playlistId,
        kind: StreamKind.live,
        query: base,
        limit: 100,
      );
      final next = pickLowerQualityVariant(cur, siblings);
      if (next == null) {
        _noVariantFor.add(base); // don't re-query on every stall
        return;
      }
      if (!mounted || !_ownsPlayback || !_isLive || _current.url != cur.url) {
        return; // user zapped away while we searched
      }
      _liveVariant[_index] = next;
      _showQualityNotice('Slow connection — switched to ${next.name}');
      await _openAt(_index);
    } finally {
      _downgrading = false;
    }
  }

  void _showQualityNotice(String msg) {
    _qualityNoticeTimer?.cancel();
    setState(() => _qualityNotice = msg);
    _qualityNoticeTimer = Timer(const Duration(seconds: 6), () {
      if (mounted) setState(() => _qualityNotice = null);
    });
  }

  bool _thumbsScheduled = false;
  bool _seekPreviews = false;
  bool _prefetchedNext = false;
  int _lastSavedPosMs = -1;

  Future<void> _onPosition(Duration pos) async {
    // Rebuild at most once per second of playback: position events arrive many
    // times a second and each setState rebuilt the whole player Stack — real
    // jank on TV boxes exactly while the buffer is still filling. Seeks stay
    // instant (they set _position directly).
    if (mounted && pos.inSeconds != _position.inSeconds) {
      setState(() => _position = pos);
    } else {
      _position = pos;
    }
    if (!_ownsPlayback || _isLive) return;
    final dur = _player.state.duration;
    if (dur.inMilliseconds <= 0) return;
    _lastPosMs = pos.inMilliseconds;
    _lastDurMs = dur.inMilliseconds;

    // Pre-resolve the NEXT episode's stream during the tail of this one, so
    // auto-advance (and pressing next) starts instantly instead of paying an
    // imdb lookup + scrape between episodes.
    if (!_prefetchedNext && _lastPosMs / _lastDurMs > 0.8) {
      _prefetchedNext = true;
      unawaited(_prefetchNextEpisode());
    }

    if (_seekPreviews && !_thumbsScheduled) {
      _thumbsScheduled = true;
      final url = _urlOverrides[_index] ?? _current.url;
      Future.delayed(const Duration(seconds: 12), () {
        if (!mounted || !_ownsPlayback) return;
        if ((_urlOverrides[_index] ?? _current.url) != url) return;
        ScrubThumbs.instance.generate(url, dur);
      });
    }

    // The resume band: never land in the credits, never re-seek a title
    // barely started.
    if (!_sought &&
        !_forceFromStart &&
        _resume != null &&
        _resume! > 0.02 &&
        _resume! < 0.9) {
      _sought = true;
      await _player.seek(
          Duration(milliseconds: (dur.inMilliseconds * _resume!).round()));
    }
    if ((pos.inMilliseconds - _lastSavedPosMs).abs() >= 5000) {
      _lastSavedPosMs = pos.inMilliseconds;
      _saveLocalProgress(pos.inMilliseconds, dur.inMilliseconds);
    }

    // Periodic durable checkpoint — the difference between "Trakt knows where
    // I am" and "Trakt finds out IF the player gets to close cleanly". A TV
    // box that is killed out of its screensaver never runs a stop scrobble,
    // and re-sending `start` (what used to happen here) does not help: per the
    // Trakt protocol only `pause`/`stop` persist playback progress, and a
    // watching status auto-expires on its own runtime anyway.
    if (_playing &&
        DateTime.now().difference(_lastCheckpointAt) >= _checkpointInterval) {
      _lastCheckpointAt = DateTime.now();
      unawaited(_syncCheckpoint());
    }
  }

  DateTime _lastCheckpointAt = DateTime.now();

  /// How often a playing title checkpoints, scaled to its own runtime: about
  /// twelve times through, so a 22-minute episode syncs every ~2 minutes and a
  /// feature every ~4. Floored so a short does not hammer, capped so a long
  /// film is never more than one interval out of date.
  Duration get _checkpointInterval {
    if (_lastDurMs <= 0) return const Duration(minutes: 2);
    final twelfth = Duration(milliseconds: _lastDurMs ~/ 12);
    if (twelfth < const Duration(seconds: 60)) {
      return const Duration(seconds: 60);
    }
    if (twelfth > const Duration(minutes: 4)) return const Duration(minutes: 4);
    return twelfth;
  }

  /// Write this moment down everywhere it needs to live: locally, in the
  /// restore record, on the account's own sync, and on Trakt.
  ///
  /// [resumeAfter] false when the app is on its way to the background — the
  /// un-pause half of the Trakt cycle would be claiming we are still watching.
  Future<void> _syncCheckpoint({bool resumeAfter = true}) async {
    if (!_ownsPlayback || _isLive || _lastDurMs <= 0) return;
    _saveLocalProgress(_lastPosMs, _lastDurMs);
    unawaited(_pushSync());
    await _scrobbleCheckpoint(resumeAfter: resumeAfter);
  }

  /// Ship queued local writes (progress included) to the account's own sync,
  /// so the phone knows where the TV got to without waiting on Trakt.
  Future<void> _pushSync() async {
    try {
      final sync = await ref.read(syncServiceProvider.future);
      await sync.pushPull();
    } catch (_) {/* the next checkpoint retries */}
  }

  /// A Trakt checkpoint, in the order the protocol defines: `pause` is the
  /// call that persists playback progress (`start` does not), and `start`
  /// straight after is the documented un-pause, so "watching now" stays
  /// truthful between checkpoints. Ordered, not fired together — two racing
  /// unawaited posts could arrive the wrong way round and leave the account
  /// showing paused.
  Future<void> _scrobbleCheckpoint({bool resumeAfter = true}) async {
    if (_isLive) return;
    final svc = ref.read(traktServiceProvider).valueOrNull;
    if (svc == null) return;
    final (title, isShow, season, episode) = _scrobbleIdentity();
    await svc.scrobble('pause', title,
        isShow: isShow,
        season: season,
        episode: episode,
        progressPct: _progressPct);
    if (!resumeAfter || !mounted || !_ownsPlayback || !_playing) return;
    await svc.scrobble('start', title,
        isShow: isShow,
        season: season,
        episode: episode,
        progressPct: _progressPct);
  }

  DateTime _lastBackgroundAt = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_ownsPlayback || state == AppLifecycleState.resumed) return;
    // inactive/hidden/paused/detached all mean "about to stop being on
    // screen". Debounced because iOS emits inactive for things as small as a
    // Control Centre swipe, and each of these is two network calls.
    final now = DateTime.now();
    if (now.difference(_lastBackgroundAt) < const Duration(seconds: 10)) return;
    _lastBackgroundAt = now;
    unawaited(_syncCheckpoint(resumeAfter: false));
  }

  /// Stable per-episode key for the current item, or null if it isn't a
  /// season/episode-identified series episode.
  String? _episodeKey() {
    final (title, isShow, season, episode) = _scrobbleIdentity();
    if (!isShow || season == null || episode == null) return null;
    return episodeKey(title, season, episode);
  }

  // ---- Trakt scrobbling ----------------------------------------------------

  (String, bool, int?, int?) _scrobbleIdentity() {
    final ctx = widget.playContext;
    final isShow = ctx?.isShow ?? _current.kind == StreamKind.series;
    int? season, episode;
    if (ctx?.episodes != null && _index < ctx!.episodes!.length) {
      (season, episode) = ctx.episodes![_index];
    } else if (isShow) {
      final m = RegExp(r'^S(\d+)E(\d+)').firstMatch(_current.name);
      season = int.tryParse(m?.group(1) ?? '');
      episode = int.tryParse(m?.group(2) ?? '');
    }
    final raw = ctx?.title ?? _current.name;
    return (cleanTitle(raw).title, isShow, season, episode);
  }

  double get _progressPct =>
      _lastDurMs > 0 ? (_lastPosMs / _lastDurMs * 100.0).clamp(0, 100) : 0;

  void _scrobble(String action) {
    if (_isLive) return;
    final (title, isShow, season, episode) = _scrobbleIdentity();
    ref.read(traktServiceProvider).valueOrNull?.scrobble(action, title,
        isShow: isShow,
        season: season,
        episode: episode,
        progressPct: _progressPct);
  }

  /// One write path for local progress. VOD is keyed by the portable title
  /// key — never by stream id, which is destroyed on every re-sync and whose
  /// `progress` rows are now a rebuilt projection. Live keeps a direct
  /// id-keyed recency write (no title identity, never syncs).
  void _saveLocalProgress(int posMs, int durMs) {
    final repo = ref.read(repositoryProvider).valueOrNull;
    if (repo == null) return;
    if (_isLive) {
      final id = _current.id;
      if (id != null) unawaited(repo.db.saveLiveProgress(id, posMs, durMs));
      return;
    }
    final ek = _episodeKey() ??
        (_current.kind != StreamKind.series
            ? movieProgressKey(_current.name)
            : null);
    if (ek != null) {
      unawaited(repo.db.saveEpisodeProgress(ek, posMs, durMs));
    }
  }

  void _checkpoint() {
    if (_isLive || _lastDurMs <= 0) return;
    _saveLocalProgress(_lastPosMs, _lastDurMs);
    // Push at close, not per-checkpoint (a 2h film would be 1,440 requests;
    // the outbox coalesces per key, so close-time carries the final spot).
    unawaited(() async {
      try {
        final sync = await ref.read(syncServiceProvider.future);
        await sync.pushPull();
      } catch (_) {}
    }());
    // Stop scrobble, then re-pull Trakt's resume points so the cached playback
    // snapshot (which feeds the Continue Watching overlay) reflects this
    // session the moment the player closes — not after the 6h cache TTL.
    final svc = ref.read(traktServiceProvider).valueOrNull;
    if (svc == null) return;
    final (title, isShow, season, episode) = _scrobbleIdentity();
    unawaited(svc
        .scrobble('stop', title,
            isShow: isShow,
            season: season,
            episode: episode,
            progressPct: _progressPct)
        .then((_) => svc.refreshPlaybackCache()));
    // The play that just ended may have left a Trakt write in the outbox, and
    // only a down→up edge on [isOnlineProvider] triggers the flush that gets
    // it out. NetworkStatus never probes on its own while it believes it is
    // online, so an offline stretch that began with the app already running
    // (airplane mode mid-flight, downloads playing) would go unnoticed and the
    // queue would sit there until the next cold start. One probe here closes
    // that loop: if we are offline it starts polling, and the poll is what
    // eventually delivers this session to Trakt.
    unawaited(ref.read(isOnlineProvider.notifier).refresh());
  }

  void _skip(int delta) {
    final next = _index + delta;
    if (next < 0 || next >= _queue.length) return;
    _checkpoint();
    _openAt(next);
  }

  /// Reset the checkpoint clock when a new title starts, so episode one's
  /// elapsed time doesn't make episode two checkpoint the instant it opens.
  void _restartCheckpointClock() => _lastCheckpointAt = DateTime.now();

  /// The closing checkpoint lives here, not in [dispose]: `ref` already throws
  /// by the time dispose runs, and that throw used to abort the whole teardown
  /// — final progress and Trakt stop unsent, stream listeners leaked, and
  /// [PlaybackEngine.stopPlayback] never reached.
  @override
  void deactivate() {
    _checkpoint();
    super.deactivate();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_brightnessTouched) {
      // Hand the system its brightness back — the override was player-only.
      unawaited(ScreenBrightness.instance
          .resetApplicationScreenBrightness()
          .catchError((_) {}));
    }
    if (!_wasFullscreen) unawaited(DesktopWindow.setFullscreen(false));
    _unlockHintTimer?.cancel();
    _autoSubsTimer?.cancel();
    _brightness.dispose();
    _hideTimer?.cancel();
    _digitTimer?.cancel();
    _previewTimer?.cancel();
    _seekFlashTimer?.cancel();
    _longStallTimer?.cancel();
    _qualityNoticeTimer?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    _rootFocus.dispose();
    _playFocus.dispose();
    if (_active == this) _active = null;
    ScrubThumbs.instance.cancel();
    unawaited(PlaybackEngine.instance.stopPlayback());
    super.dispose();
  }

  // ---- Controls visibility -------------------------------------------------

  void _showControls({bool focusFirst = true}) {
    if (!mounted) return;
    if (!_controlsVisible || !_chromeMounted) {
      setState(() {
        _controlsVisible = true;
        _chromeMounted = true;
      });
    }
    _resetHideTimer();
    if (focusFirst) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _controlsVisible && _panel == _Panel.none) {
          _playFocus.requestFocus();
        }
      });
    }
  }

  void _resetHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 5), _hideControls);
  }

  void _hideControls() {
    if (!mounted || !_controlsVisible) return;
    // Never auto-hide while paused — a paused player with no chrome reads as
    // frozen (a 1.0 paper-cut this redesign fixes).
    if (!_playing && !_isLive) {
      _resetHideTimer();
      return;
    }
    setState(() => _controlsVisible = false);
    _rootFocus.requestFocus();
  }

  void _openPanel(_Panel p) {
    setState(() {
      _panel = p;
      _controlsVisible = true;
      _chromeMounted = true;
    });
    _hideTimer?.cancel();
  }

  void _closePanel() {
    setState(() => _panel = _Panel.none);
    _showControls(focusFirst: true);
  }

  // ---- Playback actions ----------------------------------------------------

  void _togglePlay() {
    final wasPlaying = _playing;
    _player.playOrPause();
    _resetHideTimer();
    if (!wasPlaying) {
      _scrobble('start');
      return;
    }
    // Pausing is the walk-away moment — the one most likely to be followed by
    // a screensaver and a kill. So it is a full checkpoint, not just a pause
    // scrobble: local progress, the restore record and the account sync all
    // land here too. resumeAfter is false because we are, in fact, paused.
    _lastCheckpointAt = DateTime.now();
    unawaited(_syncCheckpoint(resumeAfter: false));
  }

  void _seekBy(int secs) {
    if (_isLive) return;
    var target = _position + Duration(seconds: secs);
    if (target < Duration.zero) target = Duration.zero;
    if (_duration > Duration.zero && target > _duration) target = _duration;
    _player.seek(target);
    setState(() => _position = target);
    _flashSeek(secs < 0 ? -1 : 1);
    _resetHideTimer();
  }

  /// Pulse the directional ±30s indicator (fades in, then out).
  void _flashSeek(int dir) {
    setState(() {
      _seekFlashDir = dir;
      _seekFlashOn = true;
    });
    _seekFlashTimer?.cancel();
    _seekFlashTimer = Timer(const Duration(milliseconds: 620), () {
      if (mounted) setState(() => _seekFlashOn = false);
    });
  }

  /// Seek to an absolute position (pointer tap/drag on the track).
  void _seekTo(Duration d) {
    if (_isLive) return;
    _player.seek(d);
    setState(() => _position = d);
    _flashPreview(d);
    _resetHideTimer();
  }

  /// Show the position/frame preview bubble briefly after a keyboard seek.
  void _flashPreview(Duration at) {
    setState(() => _previewPos = at);
    _previewTimer?.cancel();
    _previewTimer = Timer(const Duration(milliseconds: 1100), () {
      if (mounted) setState(() => _previewPos = null);
    });
  }

  void _cycleRate() {
    const rates = [1.0, 1.5, 2.0, 0.5];
    final next = rates[(rates.indexOf(_rate) + 1) % rates.length];
    setState(() => _rate = next);
    unawaited(_player.setRate(next));
    _resetHideTimer();
  }

  void _toggleFill() {
    setState(() => _fill = !_fill);
    _resetHideTimer();
  }

  Future<void> _toggleFavorite() async {
    if (_current.id == null) return;
    final favs = ref.read(favoriteIdsProvider).valueOrNull ?? const <int>{};
    final off = ref.read(archiveProvider).valueOrNull?.offMyList ?? const {};
    // Same answer the heart shows: finished titles are out of the list.
    final inList =
        favs.contains(_current.id) && !off.contains(favKeyForItem(_current));
    await setFavorite(ref, _current, !inList);
  }

  /// In-player source switch (IPTV ↔ Real-Debrid), keeping the position.
  Future<void> _pickSource() async {
    _resetHideTimer();
    final ctx = widget.playContext;
    final isShow = ctx?.isShow ?? _current.kind == StreamKind.series;
    final se = ctx?.episodes != null && _index < ctx!.episodes!.length
        ? ctx.episodes![_index]
        : null;
    // For a series episode the current url IS the IPTV stream; for a movie the
    // context carries the resolved library url (we may be on Debrid right now).
    final iptvUrl = isShow ? _current.url : (ctx?.iptvUrl ?? _current.url);
    final picked = await showAuroraSourceSheet(
      context,
      ref,
      title: ctx?.title ?? _current.name,
      isShow: isShow,
      season: se?.$1,
      episode: se?.$2,
      iptvUrl: iptvUrl,
      currentUrl: _urlOverrides[_index] ?? _current.url,
    );
    if (picked == null || !mounted) return;
    final resumeAt = _position;
    _sought = true;
    setState(() {
      _urlOverrides[_index] = picked.url;
      _buffering = true;
    });
    // An explicit pick is the strongest "play THIS one next time" signal.
    _usedRemembered.remove(_index);
    _freshRetried.remove(_index);
    _persistChoice(_index, picked.url, label: picked.label);
    await _load();
    if (!_isLive && resumeAt > Duration.zero) {
      await _player.seek(resumeAt);
    }
  }

  /// Fetch an English subtitle track from OpenSubtitles and attach it — the
  /// "else" path when a stream ships without English subs baked in.
  Future<void> _fetchOnlineSubs() async {
    if (_fetchingSubs) return;
    setState(() => _fetchingSubs = true);
    final messenger = ScaffoldMessenger.of(context);
    void toast(String m) => messenger.showSnackBar(SnackBar(
        backgroundColor: Aurora.bgRaised,
        content: Text(m, style: const TextStyle(color: Aurora.text))));
    try {
      final (title, isShow, season, episode) = _scrobbleIdentity();
      final imdb = await imdbIdForTitle(ref, title, isShow: isShow);
      if (imdb == null) {
        toast('Couldn\'t match this title for subtitles.');
        return;
      }
      final srt = await OpenSubtitlesService()
          .englishSrt(imdb, season: season, episode: episode);
      if (srt == null) {
        toast('No English subtitles found online.');
        return;
      }
      await _chooseSubtitle(
          SubtitleTrack.data(srt, title: 'English (online)', language: 'en'));
      toast('English subtitles loaded.');
      _closePanel();
    } catch (_) {
      toast('Subtitle search failed.');
    } finally {
      if (mounted) setState(() => _fetchingSubs = false);
    }
  }

  void _switchTo(int i) {
    _closePanel();
    if (i == _index) return;
    _checkpoint();
    _openAt(i);
    _showControls(focusFirst: false);
  }

  // ---- Live zapping --------------------------------------------------------

  void _zap(int delta) {
    if (!_isLive || !_hasQueue) return;
    var next = (_index + delta) % _queue.length;
    if (next < 0) next = _queue.length - 1;
    _openAt(next);
    _showControls(focusFirst: false);
  }

  void _onDigit(String d) {
    if (!_isLive) return;
    _digitTimer?.cancel();
    setState(() =>
        _digits = (_digits + d).substring(0, (_digits.length + 1).clamp(0, 4)));
    _digitTimer = Timer(const Duration(milliseconds: 1600), _commitDigits);
  }

  void _commitDigits() {
    final n = int.tryParse(_digits);
    setState(() => _digits = '');
    if (n == null) return;
    var target = _queue.indexWhere((e) => e.num == n);
    if (target < 0 && n >= 1 && n <= _queue.length) target = n - 1;
    if (target >= 0) {
      _openAt(target);
      _showControls(focusFirst: false);
    }
  }

  // ---- Root key handling ---------------------------------------------------

  KeyEventResult _onRootKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    // Locked: swallow everything, just surface the unlock pill.
    if (_locked) {
      _pokeUnlockHint();
      return KeyEventResult.handled;
    }
    final k = event.logicalKey;

    // Space toggles play/pause everywhere.
    if (k == LogicalKeyboardKey.space) {
      _togglePlay();
      _showControls(focusFirst: false);
      return KeyEventResult.handled;
    }
    // Media keys work regardless of chrome state.
    if (k == LogicalKeyboardKey.mediaPlayPause ||
        k == LogicalKeyboardKey.mediaPlay ||
        k == LogicalKeyboardKey.mediaPause) {
      _togglePlay();
      _showControls(focusFirst: false);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.mediaFastForward) {
      _seekBy(_seekStep);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.mediaRewind) {
      _seekBy(-_seekStep);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.mediaTrackNext) {
      _isLive ? _zap(1) : _skip(1);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.mediaTrackPrevious) {
      _isLive ? _zap(-1) : _skip(-1);
      return KeyEventResult.handled;
    }
    // Live: channel keys + number entry.
    if (_isLive) {
      if (k == LogicalKeyboardKey.channelUp) {
        _zap(1);
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.channelDown) {
        _zap(-1);
        return KeyEventResult.handled;
      }
      final digit = _digitKeys[k];
      if (digit != null) {
        _onDigit(digit);
        _showControls(focusFirst: false);
        return KeyEventResult.handled;
      }
    }

    if (!_wakeKeys.contains(k)) return KeyEventResult.ignored;

    if (!_controlsVisible) {
      // Chrome hidden: give arrows immediate meaning, then wake.
      if (!_isLive && k == LogicalKeyboardKey.arrowLeft) {
        _seekBy(-_seekStep);
        return KeyEventResult.handled;
      }
      if (!_isLive && k == LogicalKeyboardKey.arrowRight) {
        _seekBy(_seekStep);
        return KeyEventResult.handled;
      }
      // Up/Down no longer zap channels — they just wake the chrome so the user
      // switches channels deliberately from the Channels panel (or dedicated
      // channel/media keys). Falls through to _showControls() below.
      if (_nextUpVisible &&
          (k == LogicalKeyboardKey.select ||
              k == LogicalKeyboardKey.enter ||
              k == LogicalKeyboardKey.gameButtonA)) {
        _skip(1);
        return KeyEventResult.handled;
      }
      _showControls();
      return KeyEventResult.handled;
    }
    // Controls already visible — keep them alive, let focus traversal work.
    _resetHideTimer();
    return KeyEventResult.ignored;
  }

  bool get _nextUpVisible {
    if (_isLive || !_hasQueue || _index >= _queue.length - 1) return false;
    if (_duration.inSeconds <= 60) return false;
    final remaining = _duration - _position;
    return remaining.inSeconds > 0 && remaining.inSeconds <= 45;
  }

  static String _fmt(Duration d) {
    final h = d.inHours;
    final mm = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final ss = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
  }

  // ---- Build ---------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final isFav = _current.id != null && watchInMyList(ref, _current);
    final rdOn = ref.watch(rdEnabledProvider).valueOrNull ?? false;
    final showSpinner = _buffering && !_reconnecting && _error == null;
    final panelOpen = _panel != _Panel.none;
    final pausedPinned = !_playing && !_isLive && _error == null;

    final phone = _phoneUi(context);

    return PopScope(
      canPop: !_locked && !panelOpen && (!_controlsVisible || pausedPinned),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          PlaybackEngine.instance.pauseNow();
        } else if (_locked) {
          _pokeUnlockHint(); // back doesn't escape the lock
        } else if (panelOpen) {
          _closePanel();
        } else if (_controlsVisible) {
          _hideControls();
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Focus(
          focusNode: _rootFocus,
          autofocus: true,
          skipTraversal: true,
          canRequestFocus: true,
          onKeyEvent: _onRootKey,
          child: MouseRegion(
            cursor: (_controlsVisible || panelOpen)
                ? MouseCursor.defer
                : SystemMouseCursors.none,
            onHover: (_) {
              if (!_locked) _showControls(focusFirst: false);
            },
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: _onVideoTap,
              child: Stack(children: [
                Center(
                  child: _error != null
                      ? _ErrorView(message: _error!, name: _current.name)
                      : Video(
                          controller: _controller,
                          controls: NoVideoControls,
                          fit: _fill ? BoxFit.cover : BoxFit.contain,
                        ),
                ),
                if (_reconnecting)
                  const ColoredBox(
                    color: Color(0x8C000000),
                    child: Center(
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        CircularProgressIndicator(color: Colors.white),
                        SizedBox(height: 16),
                        Text('Reconnecting to live stream…',
                            style:
                                TextStyle(color: Colors.white, fontSize: 13.5)),
                      ]),
                    ),
                  )
                else if (showSpinner && !_controlsVisible)
                  const Center(
                      child: CircularProgressIndicator(color: Colors.white)),
                // Paused dim. Positioned.fill for the same reason as the
                // panel scrim: a childless ColoredBox in a Stack lays out to
                // Size.zero, so this has never actually dimmed anything.
                //
                // The alpha is animated, NOT an Opacity around a fixed colour.
                // A partial Opacity over a subtree with no layer of its own
                // means a full-screen saveLayer every frame of the fade —
                // over decoded video, on a TV — to accomplish something a
                // colour tween does for free.
                Positioned.fill(
                  child: IgnorePointer(
                    child: AnimatedContainer(
                      duration: Aurora.slow,
                      color: (!_playing && !_buffering && _error == null)
                          ? const Color(0x40000000)
                          : const Color(0x00000000),
                    ),
                  ),
                ),
                // ---- Controls ----
                IgnorePointer(
                  ignoring: !_controlsVisible,
                  child: ExcludeFocus(
                    excluding: !_controlsVisible || panelOpen,
                    child: AnimatedOpacity(
                      opacity: _controlsVisible ? 1 : 0,
                      duration: Aurora.normal,
                      onEnd: () {
                        if (mounted && !_controlsVisible && _chromeMounted) {
                          setState(() => _chromeMounted = false);
                        }
                      },
                      // Boundary inside the fade: the chrome covers the whole
                      // frame, so without one every frame of every show/hide
                      // re-rasterises all of it into an offscreen buffer the
                      // size of the video. With one it rasters once and the
                      // fade is a compositor opacity — which is why the
                      // controls now appear over 4K without a hitch.
                      child: _chromeMounted
                          ? RepaintBoundary(
                              child: _Chrome(
                                isFav: isFav,
                                rdOn: rdOn,
                                spinner: showSpinner,
                                phone: phone,
                                state: this,
                              ),
                            )
                          : const SizedBox.shrink(),
                    ),
                  ),
                ),
                // ---- Mobile: Netflix-style brightness rail (left) ----
                //
                // Inset by the display cutout, not a fixed 12. In landscape
                // the notch/Dynamic Island eats the whole left edge — ~59pt
                // on a 16 Pro Max — so a hard-coded gutter parked the rail
                // *underneath* it and the control simply wasn't there. Reading
                // viewPadding (not padding, which a Stack ancestor may already
                // have consumed) keeps it clear of every cutout on every
                // phone, and off the rounded corners on the ones without.
                if (phone && _controlsVisible && !_locked && _error == null)
                  Positioned(
                    left: 12 + MediaQuery.viewPaddingOf(context).left,
                    top: 0,
                    bottom: 0,
                    child: Center(
                      child: _BrightnessRail(
                        brightness: _brightness,
                        onChanged: _setBrightness,
                        onActivity: _resetHideTimer,
                      ),
                    ),
                  ),
                // ---- Mobile: screen-lock unlock pill ----
                // `phone &&` matters: the pill is a pointer-only
                // GestureDetector and the locked state swallows every remote
                // key, so a TV that somehow entered lock had no way out.
                if (phone && _locked)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 44,
                    child: IgnorePointer(
                      ignoring: !_unlockHintOn,
                      child: AnimatedOpacity(
                        opacity: _unlockHintOn ? 1 : 0,
                        duration: Aurora.normal,
                        child: Center(
                          child: GestureDetector(
                            onTap: _unlock,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 18, vertical: 11),
                              decoration: BoxDecoration(
                                color: const Color(0xE60C0E15),
                                borderRadius: BorderRadius.circular(26),
                                border: Border.all(color: Aurora.hairline),
                                boxShadow: const [
                                  BoxShadow(
                                      color: Colors.black54, blurRadius: 18),
                                ],
                              ),
                              child: const Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Icons.lock_open_rounded,
                                        size: 17, color: Colors.white),
                                    SizedBox(width: 8),
                                    Text('Tap to unlock',
                                        style: TextStyle(
                                            color: Colors.white,
                                            fontSize: 13.5,
                                            fontWeight: FontWeight.w700)),
                                  ]),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                // ±30s directional seek flash (keyboard/remote seeks).
                _SeekFlash(dir: _seekFlashDir, on: _seekFlashOn),
                if (_nextUpVisible)
                  Positioned(
                    right: 28,
                    bottom: _controlsVisible ? 150 : 36,
                    child: _NextUpCard(
                      item: _queue[_index + 1],
                      showTitle: widget.playContext?.title,
                      episode:
                          widget.playContext?.episodes?.elementAtOrNull(_index + 1),
                      secondsLeft: (_duration - _position).inSeconds,
                      focusable: _controlsVisible,
                      onPlay: () => _skip(1),
                    ),
                  ),
                if (_digits.isNotEmpty)
                  Positioned(
                    top: 40,
                    right: 40,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 18, vertical: 10),
                      decoration: BoxDecoration(
                        color: const Color(0xD906070B),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: Aurora.hairline),
                      ),
                      child: Text(_digits,
                          style: const TextStyle(
                              fontSize: 30,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 6,
                              color: Colors.white,
                              fontFeatures: [FontFeature.tabularFigures()])),
                    ),
                  ),
                // Auto quality fallback notice ("Slow connection — switched
                // to ESPN HD"). Purely informational, fades after a few secs.
                if (_qualityNotice != null)
                  Positioned(
                    top: 40,
                    left: 40,
                    child: IgnorePointer(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 12),
                        decoration: BoxDecoration(
                          color: const Color(0xD906070B),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: Aurora.hairline),
                        ),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          const Icon(Icons.network_check_rounded,
                              size: 18, color: Colors.amber),
                          const SizedBox(width: 10),
                          Text(_qualityNotice!,
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600)),
                        ]),
                      ),
                    ),
                  ),
                if (_hasQueue)
                  AuroraSidePanel(
                    open: _panel == _Panel.queue,
                    title: _isLive ? 'Channels' : 'Episodes',
                    onClose: _closePanel,
                    child: _QueueList(
                      queue: _queue,
                      episodes: widget.playContext?.episodes,
                      overviews: widget.playContext?.overviews,
                      showTitle: widget.playContext?.title,
                      currentIndex: _index,
                      isLive: _isLive,
                      onSelect: _switchTo,
                    ),
                  ),
                AuroraSidePanel(
                  open: _panel == _Panel.audio,
                  title: 'Audio',
                  onClose: _closePanel,
                  child: _TrackList(
                    options: [
                      for (final t in _player.state.tracks.audio)
                        if (t != AudioTrack.no() && t != AudioTrack.auto())
                          (
                            _trackLabel(t.title, t.language, t.id),
                            _player.state.track.audio == t,
                            () => _player.setAudioTrack(t)
                          ),
                    ],
                    onDone: _closePanel,
                  ),
                ),
                AuroraSidePanel(
                  open: _panel == _Panel.subtitles,
                  title: 'Subtitles',
                  onClose: _closePanel,
                  child: Column(children: [
                    // Online fetch — the fallback when no English subs are baked
                    // into the stream.
                    AuroraOptionRow(
                      label: _fetchingSubs
                          ? 'Searching OpenSubtitles…'
                          : 'Search online (English)',
                      sublabel: 'Fetch & attach from OpenSubtitles',
                      selected: false,
                      onSelect: _fetchingSubs ? () {} : _fetchOnlineSubs,
                    ),
                    const Divider(
                        height: 12,
                        color: Aurora.hairline,
                        indent: 16,
                        endIndent: 16),
                    Expanded(
                      child: _TrackList(
                        options: [
                          (
                            'Off',
                            _isActiveSub(SubtitleTrack.no()),
                            () => _chooseSubtitle(SubtitleTrack.no())
                          ),
                          // A downloaded subtitle is not in mpv's track list —
                          // it is raw SRT data — so it needs its own row, or
                          // fetching one leaves the panel showing nothing
                          // selected while subtitles are plainly on screen.
                          if (_subtitleChoice != null && _subtitleChoice!.data)
                            (
                              'Downloaded subtitle',
                              true,
                              () => _chooseSubtitle(_subtitleChoice!)
                            ),
                          for (final t in _player.state.tracks.subtitle)
                            if (t != SubtitleTrack.no() &&
                                t != SubtitleTrack.auto())
                              (
                                _trackLabel(t.title, t.language, t.id),
                                _isActiveSub(t),
                                () => _chooseSubtitle(t)
                              ),
                        ],
                        onDone: _closePanel,
                      ),
                    ),
                  ]),
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  static String _trackLabel(String? title, String? language, String id) {
    final parts = [
      if (title != null && title.isNotEmpty) title,
      if (language != null && language.isNotEmpty) language.toUpperCase(),
    ];
    return parts.isEmpty ? 'Track $id' : parts.join(' · ');
  }
}

// ---------------------------------------------------------------------------
// Chrome — top bar, centre transport, bottom progress. A Stack (not a Column
// of Spacers) so the progress bar is *always* pinned to the bottom edge and
// can never be pushed off-screen.
// ---------------------------------------------------------------------------

class _Chrome extends StatelessWidget {
  const _Chrome({
    required this.isFav,
    required this.rdOn,
    required this.spinner,
    required this.phone,
    required this.state,
  });

  final bool isFav;
  final bool rdOn;
  final bool spinner;

  /// Touch phone layout — gates the screen-lock action.
  final bool phone;
  final _AuroraPlayerScreenState state;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xC2000000), Color(0x00000000), Color(0xD9000000)],
          stops: [0.0, 0.4, 1.0],
        ),
      ),
      child: SafeArea(
        child: Stack(children: [
          Positioned(top: 8, left: 20, right: 20, child: _topBar(context)),
          Center(child: _centreTransport()),
          Positioned(
            left: 24,
            right: 24,
            bottom: 14,
            child:
                state._isLive ? _LiveBanner(item: state._current) : _timeline(),
          ),
        ]),
      ),
    );
  }

  Widget _topBar(BuildContext context) {
    final (title, _, season, episode) = state._scrobbleIdentity();
    final Widget? sub;
    if (state._isLive) {
      final group = state._current.groupTitle ?? '';
      sub = group.isEmpty
          ? null
          : Text(group,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12.5, color: Aurora.textDim));
    } else if (season != null && episode != null) {
      sub = _EpisodeLine(
          showTitle: title,
          season: season,
          episode: episode,
          raw: state._current.name);
    } else {
      sub = null;
    }

    return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      AuroraIconButton(
        icon: Icons.arrow_back_rounded,
        tooltip: 'Back',
        onActivity: state._resetHideTimer,
        onPressed: () {
          PlaybackEngine.instance.pauseNow();
          Navigator.of(context).pop();
        },
      ),
      const SizedBox(width: 16),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 4),
            Row(children: [
              if (state._isLive) ...[
                const LiveBadge(),
                const SizedBox(width: 10),
              ],
              Flexible(
                child: Text(
                  state._isLive ? state._current.name : title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w800,
                      color: Colors.white,
                      letterSpacing: -0.3),
                ),
              ),
            ]),
            if (sub != null || state._playingLocalFile)
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: Row(children: [
                  if (sub != null) Flexible(child: sub),
                  // The rule is "a download always wins over a stream", which
                  // is invisible by design — this is the one line that says
                  // which source you actually got, without becoming a banner.
                  if (state._playingLocalFile) ...[
                    if (sub != null) const SizedBox(width: 8),
                    const OfflineChip(dense: true),
                  ],
                ]),
              ),
          ],
        ),
      ),
      const SizedBox(width: 12),
      // Actions hug the top-right corner: a fixed-size Row (not a Flexible that
      // would split the row's free space with the title and drift to centre).
      Row(mainAxisSize: MainAxisSize.min, children: _actions()),
    ]);
  }

  List<Widget> _actions() {
    const gap = SizedBox(width: 8);
    return [
      if (phone) ...[
        AuroraIconButton(
          icon: Icons.lock_outline_rounded,
          tooltip: 'Lock screen',
          onActivity: state._resetHideTimer,
          onPressed: state._lockScreen,
        ),
        gap,
      ],
      if (state._hasQueue) ...[
        AuroraIconButton(
          icon: state._isLive
              ? Icons.format_list_bulleted_rounded
              : Icons.video_library_outlined,
          tooltip: state._isLive ? 'Channels' : 'Episodes',
          onActivity: state._resetHideTimer,
          onPressed: () => state._openPanel(_Panel.queue),
        ),
        gap,
      ],
      if (!state._isLive) ...[
        AuroraIconButton(
          icon: Icons.speed_rounded,
          tooltip: 'Speed (${state._rate}x)',
          active: state._rate != 1.0,
          onActivity: state._resetHideTimer,
          onPressed: state._cycleRate,
        ),
        gap,
      ],
      AuroraIconButton(
        icon:
            state._fill ? Icons.fit_screen_rounded : Icons.aspect_ratio_rounded,
        tooltip: state._fill ? 'Fill' : 'Fit',
        active: state._fill,
        onActivity: state._resetHideTimer,
        onPressed: state._toggleFill,
      ),
      gap,
      if (!state._isLive) ...[
        AuroraIconButton(
          icon: Icons.closed_caption_outlined,
          tooltip: 'Subtitles',
          onActivity: state._resetHideTimer,
          onPressed: () => state._openPanel(_Panel.subtitles),
        ),
        gap,
      ],
      AuroraIconButton(
        icon: Icons.multitrack_audio_rounded,
        tooltip: 'Audio',
        onActivity: state._resetHideTimer,
        onPressed: () => state._openPanel(_Panel.audio),
      ),
      if (!state._isLive && rdOn) ...[
        gap,
        AuroraIconButton(
          icon: Icons.swap_horiz_rounded,
          tooltip: 'Switch source',
          onActivity: state._resetHideTimer,
          onPressed: state._pickSource,
        ),
      ],
      if (state._current.id != null) ...[
        gap,
        AuroraIconButton(
          icon: isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
          active: isFav,
          tooltip: isFav ? 'Remove from My List' : 'Add to My List',
          onActivity: state._resetHideTimer,
          onPressed: state._toggleFavorite,
        ),
      ],
      if (DesktopWindow.canFullscreen) ...[
        gap,
        ValueListenableBuilder<bool>(
          valueListenable: DesktopWindow.fullscreen,
          builder: (_, full, __) => AuroraIconButton(
            icon: full
                ? Icons.fullscreen_exit_rounded
                : Icons.fullscreen_rounded,
            tooltip: full ? 'Exit full screen (Esc)' : 'Full screen (F11)',
            onActivity: state._resetHideTimer,
            onPressed: DesktopWindow.toggle,
          ),
        ),
      ],
    ];
  }

  Widget _centreTransport() {
    return Row(mainAxisSize: MainAxisSize.min, children: [
      if (!state._isLive) ...[
        AuroraIconButton(
          icon: Icons.replay_30_rounded,
          size: 26,
          tooltip: 'Back 30 seconds',
          onActivity: state._resetHideTimer,
          onPressed: () => state._seekBy(-_AuroraPlayerScreenState._seekStep),
        ),
        const SizedBox(width: 34),
      ],
      AuroraIconButton(
        focusNode: state._playFocus,
        icon: state._playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
        size: 42,
        tooltip: state._playing ? 'Pause' : 'Play',
        onActivity: state._resetHideTimer,
        // With the overlay up, ◀ ▶ navigate to the skip buttons / timeline
        // (which seek) rather than seeking directly — so remote D-pad browses
        // the visible controls. When the overlay is hidden, ◀ ▶ seek globally.
        onPressed: spinner ? () {} : state._togglePlay,
      ),
      if (!state._isLive) ...[
        const SizedBox(width: 34),
        AuroraIconButton(
          icon: Icons.forward_30_rounded,
          size: 26,
          tooltip: 'Forward 30 seconds',
          onActivity: state._resetHideTimer,
          onPressed: () => state._seekBy(_AuroraPlayerScreenState._seekStep),
        ),
      ],
    ]);
  }

  Widget _timeline() {
    return _AuroraTimeline(
      position: state._position,
      duration: state._duration,
      buffered: state._buffered,
      rate: state._rate,
      previewPos: state._previewPos,
      fmt: _AuroraPlayerScreenState._fmt,
      onSeekBy: state._seekBy,
      onSeekTo: state._seekTo,
    );
  }
}

// ---------------------------------------------------------------------------
// Timeline — always visible, scrub-free. Focus it and ◀ ▶ seek ±30s (with a
// frame preview); pointer users can also tap/drag anywhere on the track.
// ---------------------------------------------------------------------------

class _AuroraTimeline extends StatelessWidget {
  const _AuroraTimeline({
    required this.position,
    required this.duration,
    required this.buffered,
    required this.rate,
    required this.previewPos,
    required this.fmt,
    required this.onSeekBy,
    required this.onSeekTo,
  });

  final Duration position;
  final Duration duration;
  final Duration buffered;
  final double rate;
  final Duration? previewPos;
  final String Function(Duration) fmt;
  final ValueChanged<int> onSeekBy;
  final ValueChanged<Duration> onSeekTo;

  double _frac(Duration d) {
    final max = duration.inMilliseconds;
    if (max <= 0) return 0;
    return (d.inMilliseconds / max).clamp(0.0, 1.0);
  }

  void _pointerTo(Offset local, double width) {
    final max = duration.inMilliseconds;
    if (max <= 0) return;
    final f = (local.dx / width).clamp(0.0, 1.0);
    onSeekTo(Duration(milliseconds: (max * f).round()));
  }

  @override
  Widget build(BuildContext context) {
    final remaining = duration - position;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Preview bubble (after a keyboard seek).
        SizedBox(
          height: previewPos != null ? 132 : 0,
          child: previewPos != null
              ? LayoutBuilder(builder: (context, box) {
                  const bw = 200.0;
                  final x = (_frac(previewPos!) * box.maxWidth - bw / 2)
                      .clamp(0.0, (box.maxWidth - bw).clamp(0.0, 1e9));
                  return Stack(children: [
                    Positioned(
                      left: x,
                      bottom: 8,
                      child: _PreviewBubble(position: previewPos!, fmt: fmt),
                    ),
                  ]);
                })
              : null,
        ),
        _FocusableTrack(
          builder: (context, focused) {
            final active = focused;
            return LayoutBuilder(builder: (context, box) {
              return GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: (d) => _pointerTo(d.localPosition, box.maxWidth),
                onHorizontalDragUpdate: (d) =>
                    _pointerTo(d.localPosition, box.maxWidth),
                child: SizedBox(
                  height: 26,
                  width: double.infinity,
                  child: Center(
                    child: AnimatedContainer(
                      duration: Aurora.fast,
                      height: active ? 9 : 5,
                      width: double.infinity,
                      clipBehavior: Clip.antiAlias,
                      decoration: BoxDecoration(
                        color: const Color(0x3DFFFFFF),
                        borderRadius: BorderRadius.circular(5),
                        boxShadow: active
                            ? const [
                                BoxShadow(
                                    color: Color(0x55FFFFFF), blurRadius: 12)
                              ]
                            : null,
                      ),
                      // Explicit left-anchored widths — fills grow strictly
                      // left → right (never from the centre outward).
                      child: Stack(children: [
                        Positioned(
                          left: 0,
                          top: 0,
                          bottom: 0,
                          width: box.maxWidth * _frac(buffered),
                          child: const ColoredBox(color: Color(0x40FFFFFF)),
                        ),
                        Positioned(
                          left: 0,
                          top: 0,
                          bottom: 0,
                          width: box.maxWidth * _frac(position),
                          child: const DecoratedBox(
                              decoration:
                                  BoxDecoration(gradient: Aurora.gradient)),
                        ),
                      ]),
                    ),
                  ),
                ),
              );
            });
          },
          onLeft: () => onSeekBy(-30),
          onRight: () => onSeekBy(30),
        ),
        const SizedBox(height: 7),
        Row(children: [
          Text(fmt(position),
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  fontFeatures: [FontFeature.tabularFigures()])),
          const SizedBox(width: 10),
          if (rate != 1.0)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: Aurora.hairline),
              ),
              child: Text('${rate}x',
                  style: const TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: Aurora.textDim)),
            ),
          const Spacer(),
          Text('-${fmt(remaining < Duration.zero ? Duration.zero : remaining)}',
              style: const TextStyle(
                  color: Aurora.textDim,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  fontFeatures: [FontFeature.tabularFigures()])),
        ]),
      ],
    );
  }
}

/// A focus stop over the progress track. ◀ ▶ seek; it never "enters" a mode —
/// the arrows act immediately, matching the "no click" ask.
class _FocusableTrack extends StatefulWidget {
  const _FocusableTrack({
    required this.builder,
    required this.onLeft,
    required this.onRight,
  });
  final Widget Function(BuildContext, bool focused) builder;
  final VoidCallback onLeft;
  final VoidCallback onRight;

  @override
  State<_FocusableTrack> createState() => _FocusableTrackState();
}

class _FocusableTrackState extends State<_FocusableTrack> {
  final FocusNode _node = FocusNode(debugLabel: 'aurora-track');
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _node.addListener(() {
      if (mounted) setState(() => _focused = _node.hasFocus);
    });
  }

  @override
  void dispose() {
    _node.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    if (e is! KeyDownEvent && e is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (e.logicalKey == LogicalKeyboardKey.arrowLeft) {
      widget.onLeft();
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.arrowRight) {
      widget.onRight();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored; // up/down leave the track
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      focusNode: _node,
      onKeyEvent: _onKey,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: widget.builder(context, _focused),
      ),
    );
  }
}

/// Netflix-style vertical brightness control for phones: a slim glass capsule
/// on the overlay's left, sized off the viewport and inset past the display
/// cutout by its caller so it is reachable on every phone.
///
/// Tap a spot to jump there, or drag anywhere on it — the drag is relative
/// (delta-based, never snapping the level to wherever the finger landed) and
/// the capsule both grows and widens while held, so small movements read
/// accurately. The FILL is the readout: no knob riding the level, no
/// percentage pill chasing it, the way the phone's own brightness control
/// works. Each 5% step ticks a haptic. Pointer-only by design — it never takes
/// D-pad focus, so TV traversal is untouched. Listens to a notifier so a drag
/// only ever rebuilds this rail, not the player.
class _BrightnessRail extends StatefulWidget {
  const _BrightnessRail({
    required this.brightness,
    required this.onChanged,
    required this.onActivity,
  });

  final ValueListenable<double> brightness;
  final ValueChanged<double> onChanged;
  final VoidCallback onActivity;

  @override
  State<_BrightnessRail> createState() => _BrightnessRailState();
}

class _BrightnessRailState extends State<_BrightnessRail> {
  static const _iconH = 20.0;
  static const _iconGap = 14.0;
  static const _slop = 12.0; // forgiving tap area above/below the capsule
  static const _hitW = 56.0; // finger target around the 11–17px capsule

  bool _dragging = false;
  double _dragStart = 1.0; // level the drag began at
  double _dragDy = 0; // accumulated finger travel
  double _gain = 180; // pixels of travel for a full 0→1 sweep
  int _lastTick = -1; // last 5% step that fired a haptic

  void _set(double v) {
    final nv = v.clamp(0.0, 1.0);
    final tick = (nv * 20).round();
    if (tick != _lastTick) {
      _lastTick = tick;
      HapticFeedback.selectionClick();
    }
    widget.onChanged(nv);
  }

  /// Tap: jump straight to the tapped level. [dy] is local to the hit box, so
  /// the leading slop comes off before mapping onto the capsule.
  void _tapAt(double dy, double trackH) {
    widget.onActivity();
    _lastTick = -1;
    _set(1 - (dy - _slop) / trackH);
  }

  void _dragBegin() {
    widget.onActivity();
    setState(() {
      _dragging = true;
      _dragStart = widget.brightness.value.clamp(0.0, 1.0);
      _dragDy = 0;
      _lastTick = (_dragStart * 20).round();
    });
  }

  void _dragUpdate(double dy) {
    widget.onActivity();
    _dragDy += dy;
    // Relative to where the drag began: up brightens, down dims, and the level
    // never teleports to the finger.
    _set(_dragStart - _dragDy / _gain);
  }

  void _dragEnd() => setState(() => _dragging = false);

  @override
  Widget build(BuildContext context) {
    // Landscape phones are only ~400dp tall — size the rail off the viewport so
    // it never outgrows the screen it floats on.
    final avail = MediaQuery.sizeOf(context).height;
    final restH = (avail * 0.38).clamp(84.0, 156.0);
    final dragH = (avail * 0.56).clamp(restH, 216.0);
    _gain = dragH; // one full capsule of travel == 0→100%

    return ExcludeFocus(
      child: ValueListenableBuilder<double>(
        valueListenable: widget.brightness,
        builder: (context, raw, _) {
          final value = raw.clamp(0.0, 1.0);
          return TweenAnimationBuilder<double>(
            tween: Tween<double>(begin: 0, end: _dragging ? 1 : 0),
            duration: const Duration(milliseconds: 170),
            curve: Curves.easeOutCubic,
            builder: (context, t, _) {
              final h = restH + (dragH - restH) * t; // the zoom
              final w = 11.0 + 6.0 * t;
              // The box stays the size of the *grown* rail through the whole
              // zoom, and the column centres inside it — so growing the
              // capsule never walks the control up or down the screen.
              final boxH = dragH + _slop * 2 + _iconH + _iconGap;

              return SizedBox(
                width: _hitW,
                height: boxH,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    _icon(value, t),
                    const SizedBox(height: _iconGap),
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapDown: (d) => _tapAt(d.localPosition.dy, h),
                      onVerticalDragStart: (_) => _dragBegin(),
                      onVerticalDragUpdate: (d) => _dragUpdate(d.delta.dy),
                      onVerticalDragEnd: (_) => _dragEnd(),
                      onVerticalDragCancel: _dragEnd,
                      child: SizedBox(
                        width: _hitW,
                        height: h + _slop * 2,
                        child: Center(child: _capsule(value, h, w)),
                      ),
                    ),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
  }

  Widget _icon(double value, double t) => AnimatedScale(
        scale: 1 + 0.14 * t,
        duration: const Duration(milliseconds: 170),
        curve: Curves.easeOutCubic,
        child: Icon(
          value >= 0.66
              ? Icons.brightness_high_rounded
              : value >= 0.33
                  ? Icons.brightness_medium_rounded
                  : Icons.brightness_low_rounded,
          size: _iconH,
          color: Colors.white,
          shadows: const [Shadow(color: Colors.black54, blurRadius: 8)],
        ),
      );

  /// The whole control: one glass capsule, filled from the bottom to the
  /// current level. Nothing rides on top of it.
  Widget _capsule(double value, double h, double w) => Container(
        width: w,
        height: h,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: const Color(0x3DFFFFFF),
          borderRadius: BorderRadius.circular(w / 2),
          border: Border.all(color: const Color(0x2EFFFFFF), width: 0.5),
          boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 12)],
        ),
        child: Align(
          alignment: Alignment.bottomCenter,
          // BOTH factors, deliberately. A FractionallySizedBox only tightens
          // the axis it is given a factor for, and a childless DecoratedBox
          // takes the smallest size its constraints allow — so with the width
          // left loose this fill laid out zero pixels wide and the brightness
          // level was, quite literally, invisible.
          child: FractionallySizedBox(
            heightFactor: value,
            widthFactor: 1,
            child: const DecoratedBox(
              decoration: BoxDecoration(color: Colors.white),
            ),
          ),
        ),
      );
}

/// YouTube-style ±30s indicator: a rounded glass badge that flashes on the
/// left (rewind) or right (forward) and fades away.
class _SeekFlash extends StatelessWidget {
  const _SeekFlash({required this.dir, required this.on});
  final int dir;
  final bool on;

  @override
  Widget build(BuildContext context) {
    final back = dir < 0;
    return Positioned.fill(
      child: IgnorePointer(
        child: Align(
          alignment: back ? const Alignment(-0.5, 0) : const Alignment(0.5, 0),
          child: AnimatedOpacity(
            opacity: on ? 1 : 0,
            duration: Duration(milliseconds: on ? 110 : 360),
            curve: Curves.easeOut,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 18),
              decoration: const BoxDecoration(
                color: Color(0x80000000),
                shape: BoxShape.circle,
              ),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Icon(
                    back
                        ? Icons.fast_rewind_rounded
                        : Icons.fast_forward_rounded,
                    color: Colors.white,
                    size: 34),
                const SizedBox(height: 4),
                const Text('30s',
                    style: TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w800)),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

/// Timestamp + frame preview (once background grabs exist) above the thumb.
class _PreviewBubble extends StatelessWidget {
  const _PreviewBubble({required this.position, required this.fmt});
  final Duration position;
  final String Function(Duration) fmt;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: ScrubThumbs.instance.thumbs,
      builder: (context, _, __) {
        final frame = ScrubThumbs.instance.nearest(position);
        return Container(
          width: 200,
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: const Color(0xF20C0E15),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: const Color(0x66FFFFFF)),
            boxShadow: const [BoxShadow(color: Colors.black87, blurRadius: 22)],
          ),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            if (frame != null)
              ClipRRect(
                borderRadius: BorderRadius.circular(9),
                child: Image.memory(frame,
                    width: 188,
                    height: 104,
                    fit: BoxFit.cover,
                    gaplessPlayback: true),
              ),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Text(fmt(position),
                  style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w800,
                      fontSize: 15,
                      fontFeatures: [FontFeature.tabularFigures()])),
            ),
          ]),
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Live banner — channel identity + EPG now/next
// ---------------------------------------------------------------------------

class _LiveBanner extends ConsumerWidget {
  const _LiveBanner({required this.item});
  final StreamItem item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xB30A0C12),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Aurora.hairline),
      ),
      child: Row(children: [
        AuroraLogoTile(
            url: item.logo,
            width: 86,
            height: 52,
            radius: 10,
            fallbackText: item.name),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(children: [
                if (item.num != null) ...[
                  Text('${item.num}',
                      style: const TextStyle(
                          color: Aurora.accent,
                          fontSize: 13,
                          fontWeight: FontWeight.w800)),
                  const SizedBox(width: 8),
                ],
                Flexible(
                  child: Text(item.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w800,
                          color: Colors.white)),
                ),
              ]),
              const SizedBox(height: 4),
              if (item.tvgId != null && item.tvgId!.isNotEmpty)
                const Text('Live broadcast',
                    style: TextStyle(fontSize: 12.5, color: Aurora.textDim))
              else
                Text(item.groupTitle ?? 'Live broadcast',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style:
                        const TextStyle(fontSize: 12.5, color: Aurora.textDim)),
              const SizedBox(height: 2),
              const Text('CH− / CH+ or ▲ ▼ to zap · type a channel number',
                  style: TextStyle(fontSize: 10.5, color: Aurora.textFaint)),
            ],
          ),
        ),
      ]),
    );
  }
}

/// "S1 E2 · Lies" under the show title. Two lines, because on a phone the
/// action buttons leave this column narrow enough to cut most names off.
class _EpisodeLine extends ConsumerWidget {
  const _EpisodeLine({
    required this.showTitle,
    required this.season,
    required this.episode,
    required this.raw,
  });

  final String showTitle;
  final int season;
  final int episode;
  final String raw;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final name = _watchEpisodeName(ref,
        showTitle: showTitle, season: season, episode: episode, raw: raw);
    return Text(episodeLabel(season, episode, name),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 12.5, color: Aurora.textDim));
  }
}

class _NextUpCard extends ConsumerWidget {
  const _NextUpCard({
    required this.item,
    required this.showTitle,
    required this.episode,
    required this.secondsLeft,
    required this.focusable,
    required this.onPlay,
  });

  final StreamItem item;
  final String? showTitle;

  /// (season, episode) of [item]; null for a queue that isn't a series.
  final (int, int)? episode;
  final int secondsLeft;
  final bool focusable;
  final VoidCallback onPlay;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final se = episode;
    final label = se == null
        ? cleanTitle(item.name).title
        : episodeLabel(
            se.$1,
            se.$2,
            _watchEpisodeName(ref,
                showTitle: showTitle ?? '',
                season: se.$1,
                episode: se.$2,
                raw: item.name));
    final card = Container(
      width: 292,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xE60C0E15),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Aurora.hairline),
        boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 24)],
      ),
      child: Row(children: [
        AuroraImage(
            url: item.logo,
            width: 96,
            height: 54,
            radius: 9,
            fallbackText: item.name),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('Next · in ${secondsLeft}s',
                  style: const TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.8,
                      color: Aurora.accent)),
              const SizedBox(height: 3),
              Text(label,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: Colors.white)),
            ],
          ),
        ),
        const Icon(Icons.play_arrow_rounded, color: Colors.white),
      ]),
    );

    if (!focusable) return card;
    return _NextUpFocus(onActivate: onPlay, child: card);
  }
}

class _NextUpFocus extends StatefulWidget {
  const _NextUpFocus({required this.onActivate, required this.child});
  final VoidCallback onActivate;
  final Widget child;

  @override
  State<_NextUpFocus> createState() => _NextUpFocusState();
}

class _NextUpFocusState extends State<_NextUpFocus> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    return FocusableActionDetector(
      onShowFocusHighlight: (v) => setState(() => _focused = v),
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) {
          widget.onActivate();
          return null;
        }),
      },
      child: GestureDetector(
        onTap: widget.onActivate,
        child: AnimatedScale(
          scale: _focused ? 1.05 : 1.0,
          duration: Aurora.fast,
          child: widget.child,
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Queue (episodes / channels) panel
// ---------------------------------------------------------------------------

/// Channels: the flat zap list it always was. Episodes: a season browser —
/// season chips across the top (checked once every episode in them is
/// watched), then only that season's episodes as rich tiles: thumbnail,
/// title, short synopsis, watched check. Fully D-pad navigable: chips ↔ list
/// via normal traversal, current episode autofocused.
class _QueueList extends ConsumerStatefulWidget {
  const _QueueList({
    required this.queue,
    required this.episodes,
    required this.currentIndex,
    required this.isLive,
    required this.onSelect,
    this.overviews,
    this.showTitle,
  });

  final List<StreamItem> queue;
  final List<(int, int)>? episodes;
  final List<String?>? overviews;
  final String? showTitle;
  final int currentIndex;
  final bool isLive;
  final ValueChanged<int> onSelect;

  @override
  ConsumerState<_QueueList> createState() => _QueueListState();
}

class _QueueListState extends ConsumerState<_QueueList> {
  static const _tileH = 86.0;
  int? _season;

  late final ScrollController _controller = ScrollController(
    initialScrollOffset: () {
      if (widget.episodes == null) {
        return widget.currentIndex <= 2
            ? 0.0
            : (widget.currentIndex - 2) * 64.0;
      }
      final inSeason = _indicesFor(_currentSeason());
      final at = inSeason.indexOf(widget.currentIndex);
      return at <= 1 ? 0.0 : (at - 1) * _tileH;
    }(),
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  int? _seasonOf(int i) =>
      (widget.episodes != null && i < widget.episodes!.length)
          ? widget.episodes![i].$1
          : null;

  int _currentSeason() => _seasonOf(widget.currentIndex) ?? 1;

  List<int> _indicesFor(int season) => [
        for (var i = 0; i < widget.queue.length; i++)
          if (_seasonOf(i) == season) i,
      ];

  @override
  Widget build(BuildContext context) {
    if (widget.episodes == null) {
      // Live channels — flat list, unchanged.
      return ListView.builder(
        controller: _controller,
        padding: const EdgeInsets.only(bottom: 14),
        itemCount: widget.queue.length,
        itemBuilder: (context, i) {
          final it = widget.queue[i];
          final current = i == widget.currentIndex;
          return AuroraOptionRow(
            label: widget.isLive
                ? '${it.num != null ? '${it.num}  ' : ''}${it.name}'
                : cleanTitle(it.name).title,
            sublabel: current ? 'Now playing' : null,
            selected: current,
            autofocus: current,
            onSelect: () => widget.onSelect(i),
          );
        },
      );
    }

    final seasons = widget.episodes!.map((e) => e.$1).toSet().toList()..sort();
    final season = _season ?? _currentSeason();

    // Watched state: local per-episode progress merged with Trakt history.
    final prog = ref.watch(episodeProgressProvider).valueOrNull ?? const {};
    final cleanShow = cleanTitle(widget.showTitle ?? '').title;
    final trakt = cleanShow.isEmpty
        ? const <(int, int)>{}
        : (ref.watch(traktWatchedEpisodesProvider(cleanShow)).valueOrNull ??
            const <(int, int)>{});
    bool isWatched(int s, int e) =>
        (prog[episodeKey(cleanShow, s, e)]?.watched ?? false) ||
        trakt.contains((s, e));
    final watchedSeasons = <int>{
      for (final s in seasons)
        if (widget.episodes!.every((se) => se.$1 != s || isWatched(s, se.$2)))
          s,
    };

    final indices = _indicesFor(season);
    return Column(children: [
      // Season selector — chips scroll horizontally, ✓ = season fully seen.
      SizedBox(
        height: 46,
        child: FocusTraversalGroup(
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 6),
            itemCount: seasons.length,
            separatorBuilder: (_, __) => const SizedBox(width: 8),
            itemBuilder: (context, i) {
              final s = seasons[i];
              final sel = s == season;
              final done = watchedSeasons.contains(s);
              return AuroraFocusable(
                ring: false,
                scale: 1.0,
                onActivate: () => setState(() => _season = s),
                builder: (context, focused) => AnimatedContainer(
                  duration: Aurora.fast,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                  decoration: BoxDecoration(
                    color: focused
                        ? Colors.white
                        : (sel ? Aurora.glassHi : Aurora.glass),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: Aurora.hairline),
                  ),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    if (done) ...[
                      Icon(Icons.check_rounded,
                          size: 13, color: focused ? Aurora.bg : Aurora.good),
                      const SizedBox(width: 4),
                    ],
                    Text('Season $s',
                        style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: sel || focused
                                ? FontWeight.w800
                                : FontWeight.w600,
                            color: focused
                                ? Aurora.bg
                                : (sel ? Aurora.text : Aurora.textDim))),
                  ]),
                ),
              );
            },
          ),
        ),
      ),
      const Divider(
          height: 10, color: Aurora.hairline, indent: 16, endIndent: 16),
      Expanded(
        child: ListView.builder(
          controller: _controller,
          padding: const EdgeInsets.only(bottom: 14),
          itemCount: indices.length,
          itemBuilder: (context, n) {
            final i = indices[n];
            final it = widget.queue[i];
            final (s, e) = widget.episodes![i];
            final overview =
                widget.overviews != null && i < widget.overviews!.length
                    ? widget.overviews![i]
                    : null;
            final name = _watchEpisodeName(ref,
                showTitle: cleanShow, season: s, episode: e, raw: it.name);
            return _EpisodeTile(
              item: it,
              title: episodeLabel(s, e, name),
              overview: overview,
              watched: isWatched(s, e),
              current: i == widget.currentIndex,
              onSelect: () => widget.onSelect(i),
            );
          },
        ),
      ),
    ]);
  }
}

/// One episode row in the player panel: still + title + synopsis + state.
class _EpisodeTile extends StatelessWidget {
  const _EpisodeTile({
    required this.item,
    required this.title,
    required this.overview,
    required this.watched,
    required this.current,
    required this.onSelect,
  });

  final StreamItem item;
  final String title;
  final String? overview;
  final bool watched;
  final bool current;
  final VoidCallback onSelect;

  @override
  Widget build(BuildContext context) {
    return AuroraFocusable(
      radius: 12,
      scale: 1.0,
      autofocus: current,
      onActivate: onSelect,
      builder: (context, focused) => Container(
        margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: focused
              ? Aurora.glassHi
              : (current ? Aurora.glass : Colors.transparent),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
              color: current ? const Color(0x554CC2FF) : Colors.transparent),
        ),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(
            width: 104,
            height: 58,
            child: Stack(fit: StackFit.expand, children: [
              Opacity(
                opacity: watched && !current ? 0.55 : 1,
                child: AuroraImage(
                  url: item.logo,
                  width: 104,
                  height: 58,
                  radius: 8,
                  fallbackText: title,
                ),
              ),
              if (watched && !current)
                const Positioned.fill(child: CenterSeenBadge(size: 26)),
              if (current)
                const Positioned(
                  left: 4,
                  bottom: 4,
                  child: Icon(Icons.equalizer_rounded,
                      size: 14, color: Aurora.accent),
                ),
            ]),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: current
                            ? Aurora.accent
                            : (watched ? Aurora.textDim : Aurora.text))),
                const SizedBox(height: 3),
                if (current)
                  const Text('Now playing',
                      style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: Aurora.accent))
                else if (overview != null && overview!.isNotEmpty)
                  Text(overview!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 11, height: 1.35, color: Aurora.textDim))
                else if (watched)
                  const Text('Watched',
                      style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: Aurora.good)),
              ],
            ),
          ),
        ]),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Track panel
// ---------------------------------------------------------------------------

class _TrackList extends StatelessWidget {
  const _TrackList({required this.options, required this.onDone});
  final List<(String, bool, VoidCallback)> options;
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) {
    if (options.isEmpty) {
      return const Padding(
        padding: EdgeInsets.all(24),
        child: Text('No tracks available.',
            style: TextStyle(color: Aurora.textDim)),
      );
    }
    // Always give the panel a focus target so the remote can enter it — audio
    // has no "Off" row, so when the active track is "auto" nothing is marked
    // selected; fall back to autofocusing the first row.
    final anySelected = options.any((o) => o.$2);
    return ListView(
      padding: const EdgeInsets.only(bottom: 14),
      children: [
        for (final (i, (label, selected, apply)) in options.indexed)
          AuroraOptionRow(
            label: label,
            selected: selected,
            autofocus: selected || (!anySelected && i == 0),
            onSelect: () {
              apply();
              onDone();
            },
          ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Error view
// ---------------------------------------------------------------------------

class _ErrorView extends StatelessWidget {
  const _ErrorView({required this.message, required this.name});
  final String message;
  final String name;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(30),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Icon(Icons.error_outline_rounded, color: Aurora.live, size: 46),
        const SizedBox(height: 16),
        Text('Couldn\'t play "$name"',
            textAlign: TextAlign.center,
            style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w700,
                fontSize: 16)),
        const SizedBox(height: 8),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Text(message,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Aurora.textDim, fontSize: 12)),
        ),
      ]),
    );
  }
}

/// Test hook for the phone brightness control, which is otherwise reachable
/// only from inside a live player. Mirrors `debugEpisodeRow` in the series
/// screen: the widget under test is the real one, not a copy.
Widget debugBrightnessRail({
  required ValueListenable<double> brightness,
  required ValueChanged<double> onChanged,
  VoidCallback? onActivity,
}) =>
    _BrightnessRail(
      brightness: brightness,
      onChanged: onChanged,
      onActivity: onActivity ?? _noopActivity,
    );

void _noopActivity() {}

/// Test hook for the player's episode line; see [debugBrightnessRail].
Widget debugEpisodeLine({
  required String showTitle,
  required int season,
  required int episode,
  required String raw,
}) =>
    _EpisodeLine(
        showTitle: showTitle, season: season, episode: episode, raw: raw);
