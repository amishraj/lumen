import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/models.dart';
import '../../data/repositories/library_repository.dart';
import '../../data/sources/realdebrid_service.dart';
import '../../data/sources/tmdb_service.dart';
import '../../data/sources/trakt_service.dart';
import '../../state/archive.dart';
import '../../state/detail_bundle.dart';
import '../../state/providers.dart';
import '../../shared/title_keys.dart';
import '../../shared/title_utils.dart';
import '../../shared/smooth_scroll.dart';
import '../aurora_focus.dart';
import '../aurora_theme.dart';
import '../player/aurora_player.dart';
import '../widgets/aurora_badges.dart';
import '../widgets/aurora_buttons.dart';
import '../widgets/aurora_image.dart';
import '../../state/downloads.dart';

/// Series page: cinematic header, a season selector, then large episode cards.
///
/// Watch state is tracked per episode (title + S/E, so it survives IPTV↔Debrid
/// switches): watched episodes are clearly marked, an in-progress episode shows
/// a resume overlay with its percent, and opening the show jumps you straight
/// to the next episode to watch — in the right season — with a Resume shortcut.
class AuroraSeriesScreen extends ConsumerStatefulWidget {
  const AuroraSeriesScreen({
    super.key,
    required this.playlist,
    required this.series,
  });

  final Playlist playlist;
  final StreamItem series; // url holds the series_id (may be empty for TMDB)

  @override
  ConsumerState<AuroraSeriesScreen> createState() => _AuroraSeriesScreenState();
}

class _AuroraSeriesScreenState extends ConsumerState<AuroraSeriesScreen> {
  /// Resolved episodes, held in state rather than read through a FutureBuilder.
  /// The list has to be available while [build] assembles slivers: a
  /// FutureBuilder can only return ONE widget, which is what forced every
  /// episode of a season into a single Column — see the episode sliver below.
  /// null = still loading.
  List<Episode>? _episodes;
  Object? _episodesError;

  int _season = 1;
  bool _seasonChosen = false; // resume season applied once

  /// Whether we've already re-picked the season/resume episode using *real*
  /// Trakt data. Episodes load fast (local), but Trakt's watched-episodes
  /// fetch is a network call — the first pick happens with local progress
  /// only so the screen isn't blank, then gets one correction once Trakt
  /// data lands (unless the user has since picked a season themselves).
  bool _traktApplied = false;
  bool _userPickedSeason = false;

  final _scroll = SmoothScrollController();
  final GlobalKey _resumeCardKey = GlobalKey();
  bool _scrolledToResume = false;

  /// The up-next episode's focus node, owned here rather than by the card.
  ///
  /// The card is virtualised — it is built and destroyed as the reveal walk
  /// pages down to it — so the node has to outlive any single build of it.
  /// Holding it here is also what lets [_revealResumeCard] hand the remote
  /// straight to that episode once it is on screen.
  final FocusNode _resumeFocus = FocusNode(debugLabel: 'aurora-resume-episode');

  /// ep_key → progress, refreshed on entry and whenever we return from playback.
  Map<String, ({double fraction, bool watched, int updatedAt})> _prog = {};

  /// TMDB corrections gathered so far, keyed by (season, episode).
  final Map<(int, int), TmdbEpisode> _tmdb = {};

  /// (season, episode) pairs Trakt reports as watched — merged with local
  /// progress so episodes seen on another device still show a check.
  Set<(int, int)> _traktWatched = const {};

  /// Episodes the user just UN-watched locally: their Trakt tick is ignored
  /// until the (async) Trakt write lands. Without this, the OR-merge in
  /// [_isWatched] read the still-cached pre-toggle Trakt state and the cleared
  /// checkmarks visibly reappeared for a few seconds — then again on refetch.
  final Set<(int, int)> _unwatchedLocally = {};

  String get _showTitle => cleanTitle(widget.series.name).title;

  /// Show-level artwork and year for anything downloaded from this page.
  ///
  /// Read from the detail bundle the header already opened — never a fetch of
  /// its own — and falling back to the library's own logo so a download
  /// started before TMDB answers still gets a poster saved with it.
  String? get showPoster {
    final b = ref
        .read(detailBundleProvider((title: widget.series.name, isShow: true)))
        .valueOrNull;
    return b?.tmdb?.poster ?? b?.omdb?.poster ?? widget.series.logo;
  }

  String? get showYear {
    final b = ref
        .read(detailBundleProvider((title: widget.series.name, isShow: true)))
        .valueOrNull;
    final release = b?.tmdb?.releaseDate;
    return b?.omdb?.year ??
        (release != null && release.length >= 4
            ? release.substring(0, 4)
            : null);
  }

  @override
  void initState() {
    super.initState();
    _load().then((eps) {
      if (mounted) setState(() => _episodes = eps);
      unawaited(_pickUpNewEpisodes());
    }, onError: (Object e) {
      if (mounted) setState(() => _episodesError = e);
    });
    _loadProgress();
  }

  @override
  void dispose() {
    _scroll.dispose();
    _resumeFocus.dispose();
    super.dispose();
  }

  Future<void> _loadProgress() async {
    final repo = await ref.read(repositoryProvider.future);
    final p = await repo.db.episodeProgressAll();
    if (mounted) setState(() => _prog = p);
  }

  /// The page opens from what is saved on the device; if TMDB has since listed
  /// more episodes, fold them in without making anyone wait.
  Future<void> _pickUpNewEpisodes() async {
    try {
      if (!mounted) return;
      final svc = await ref.read(tmdbServiceProvider.future);
      if (!await svc.refreshShow(_showTitle) || !mounted) return;
      final eps = await _load();
      if (mounted) setState(() => _episodes = eps);
    } catch (_) {/* what's on screen stands */}
  }

  Future<List<Episode>> _load() async {
    final repo = await ref.read(repositoryProvider.future);
    final idx = await ref.read(titleIndexProvider.future);

    // EVERY library entry carrying this show — providers ship the same series
    // in several languages/qualities, each often with a different subset of
    // seasons. Merging their episode lists is what fixes "this show only has
    // 1 season here when I know it has more".
    final entries = <StreamItem>[
      if (widget.series.url.isNotEmpty) widget.series,
      ...?idx?.matches(_showTitle, kind: StreamKind.series),
    ];
    if (entries.isEmpty && widget.playlist.id != null) {
      final hits = await repo.search(
          playlistId: widget.playlist.id!,
          kind: StreamKind.series,
          query: _showTitle);
      final hit = LibraryRepository.preferEnglish(hits);
      if (hit != null) entries.add(hit);
    }
    final seenUrls = <String>{};
    final sources = [
      for (final e in entries)
        if (e.url.isNotEmpty && seenUrls.add(e.url)) e,
    ].take(4);

    // First entry wins per (season, episode) — entries are English-first, and
    // the one the user actually opened leads the list.
    final merged = <(int, int), Episode>{};
    final lists = await Future.wait([
      for (final e in sources)
        repo
            .seriesEpisodes(widget.playlist, e.url)
            .catchError((Object _) => const <Episode>[]),
    ]);
    for (final eps in lists) {
      for (final ep in eps) {
        merged.putIfAbsent((ep.season, ep.episode), () => ep);
      }
    }

    // Union in seasons the library is missing when debrid can play them —
    // and fall back to the full TMDB list for shows the library lacks.
    try {
      if (await ref.read(rdEnabledProvider.future)) {
        final have = merged.keys.map((k) => k.$1).toSet();
        final svc = await ref.read(tmdbServiceProvider.future);
        final info = await svc.lookup(_showTitle, isShow: true);
        final missing = [
          for (final s in info?.seasonNumbers ?? const <int>[])
            if (!have.contains(s)) s,
        ];
        for (final ep in await _tmdbEpisodesFor(missing)) {
          merged.putIfAbsent((ep.season, ep.episode), () => ep);
        }
      }
    } catch (_) {/* offline / no TMDB — the IPTV merge stands */}

    final out = merged.values.toList()
      ..sort((a, b) => a.season != b.season
          ? a.season.compareTo(b.season)
          : a.episode.compareTo(b.episode));
    return out;
  }

  /// TMDB-built episodes (url empty — resolved per episode via Real-Debrid at
  /// play time) for the given seasons, fetched in bounded batches so a
  /// 20-season show never trips TMDB's rate limit into missing seasons.
  Future<List<Episode>> _tmdbEpisodesFor(List<int> seasons) async {
    if (seasons.isEmpty) return const [];
    final svc = await ref.read(tmdbServiceProvider.future);
    final bySeason = <(int, List<TmdbEpisode>)>[];
    for (var i = 0; i < seasons.length; i += 4) {
      final batch = seasons.skip(i).take(4);
      bySeason.addAll(await Future.wait([
        for (final s in batch)
          svc.seasonEpisodes(_showTitle, s).then((eps) => (s, eps)),
      ]));
    }
    return [
      for (final (s, eps) in bySeason)
        for (final e in eps)
          Episode(
            id: 'tmdb:$s:${e.number}',
            title: e.name.trim().isEmpty ? 'Episode ${e.number}' : e.name,
            season: s,
            episode: e.number,
            url: '',
            plot: e.overview,
            still: e.still,
          ),
    ];
  }

  ({double fraction, bool watched, int updatedAt})? _progFor(Episode e) =>
      _prog[episodeKey(_showTitle, e.season, e.episode)];

  /// Watched if local progress says so, or Trakt has it in the show's history
  /// (unless the user just un-watched it here — local intent wins).
  bool _isWatched(Episode e) =>
      (_progFor(e)?.watched ?? false) ||
      (!_unwatchedLocally.contains((e.season, e.episode)) &&
          _traktWatched.contains((e.season, e.episode)));

  String _titleFor(Episode ep) {
    final t = _tmdb[(ep.season, ep.episode)];
    if (t != null && t.name.trim().isNotEmpty) return t.name;
    return cleanTitle(ep.title).title;
  }

  StreamItem _toItem(Episode ep) => StreamItem(
        playlistId: widget.playlist.id!,
        kind: StreamKind.series,
        name: 'S${ep.season}E${ep.episode} · ${_titleFor(ep)}',
        url: ep.url,
        logo: _tmdb[(ep.season, ep.episode)]?.still ??
            ep.still ??
            widget.series.logo,
      );

  Future<void> _play(List<Episode> all, Episode ep) async {
    final queue = all.map(_toItem).toList();
    final index = all.indexOf(ep);
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => AuroraPlayerScreen(
        item: queue[index < 0 ? 0 : index],
        queue: queue,
        startIndex: index < 0 ? 0 : index,
        playContext: AuroraPlayContext(
          title: widget.series.name,
          isShow: true,
          episodes: [for (final e in all) (e.season, e.episode)],
          overviews: [
            for (final e in all)
              _tmdb[(e.season, e.episode)]?.overview ?? e.plot,
          ],
        ),
      ),
    ));
    // Refresh seen/continue marks after watching: the per-episode checkmarks
    // in this list (local state), plus the global providers that back the
    // show's own "watched" badge and Continue Watching/Recently Watched on
    // Home — otherwise those only refreshed once this whole screen closed.
    await _loadProgress();
    if (mounted) {
      ref.invalidate(continueWatchingProvider);
      ref.invalidate(recentlyWatchedProvider);
      ref.invalidate(watchedIdsProvider);
      ref.invalidate(progressFractionsProvider);
      unawaited(ref.read(archiveServiceProvider).evaluate(widget.series.name));
    }
  }

  /// Watched status is only editable inside an explicit mode.
  ///
  /// It used to be a live "Mark Season N watched" button sitting directly under
  /// the season rail — right where focus and the cursor pass through on the way
  /// to the episodes — so wiping a season's history was one stray click away,
  /// with no confirmation and no undo. Editing is now something you opt into:
  /// nothing in the default view mutates anything, entering the mode is itself
  /// harmless, and leaving it is one press.
  bool _editingWatched = false;

  bool _markingSeason = false;

  /// Toggle a whole season's watched state. Marks unless it is already fully
  /// seen, in which case it clears.
  Future<void> _toggleSeasonWatched(List<Episode> seasonEps, int season) =>
      _writeWatched(seasonEps, !seasonEps.every(_isWatched), season: season);

  /// Flip one episode. The editor's primary action.
  Future<void> _toggleEpisodeWatched(Episode e) =>
      _writeWatched([e], !_isWatched(e));

  /// Set [target] on [eps]: locally (episode_progress) and on Trakt, then
  /// refresh every seen/continue surface.
  ///
  /// [season] non-null means "this is the whole of that season", which lets the
  /// Trakt side use the single season endpoint instead of enumerating episodes.
  Future<void> _writeWatched(List<Episode> eps, bool target,
      {int? season}) async {
    if (_markingSeason || eps.isEmpty) return;
    setState(() => _markingSeason = true);
    final seasonEps = eps;
    try {
      final repo = await ref.read(repositoryProvider.future);
      final keys = [
        for (final e in seasonEps) episodeKey(_showTitle, e.season, e.episode),
      ];
      await repo.db.setEpisodesWatched(keys, target);
      // Local intent wins the merge with (still-stale) Trakt data instantly.
      final pairs = [for (final e in seasonEps) (e.season, e.episode)];
      if (target) {
        _unwatchedLocally.removeAll(pairs);
      } else {
        _unwatchedLocally.addAll(pairs);
      }
      // Keep the series POSTER check truthful too: marking a season seen sets
      // it now (Trakt's "any episode played → show watched" semantic, without
      // the round-trip); clearing the LAST watched episodes removes it — the
      // old code left a stale check that nothing could ever clear.
      await _loadProgress();
      {
        // Portable show-level key — works for library-backed AND debrid-only
        // shows (the id-keyed variant silently skipped the latter).
        final epPrefix = '${titleKey(_showTitle)}|';
        final anyLocalWatched = _prog.entries
            .any((e) => e.value.watched && e.key.startsWith(epPrefix));
        if (target) {
          unawaited(repo.db.markWatched(showProgressKey(_showTitle)));
        } else if (!anyLocalWatched) {
          unawaited(repo.db.unmarkWatched(showProgressKey(_showTitle)));
        }
      }
      // The Trakt write is chained: its own snapshot invalidation happens
      // inside setSeasonWatched, so refetching traktWatchedEpisodes BEFORE it
      // completes just re-read the pre-toggle cache (the revert flicker).
      final svc = ref.read(traktServiceProvider).valueOrNull;
      final write = season != null
          ? svc?.setSeasonWatched(_showTitle, season, watched: target)
          : svc?.setEpisodesWatched(
              _showTitle,
              [for (final e in seasonEps) (e.season, e.episode)],
              watched: target,
            );
      unawaited(write?.then((_) {
        try {
          ref.invalidate(traktWatchedEpisodesProvider(_showTitle));
        } catch (_) {/* screen gone */}
      }));
      if (mounted) {
        ref.invalidate(episodeProgressProvider);
        ref.invalidate(continueWatchingProvider);
        ref.invalidate(recentlyWatchedProvider);
        ref.invalidate(watchedIdsProvider);
        final archive = ref.read(archiveServiceProvider);
        final archived = ref
                .read(archiveProvider)
                .valueOrNull
                ?.shows
                .containsKey(showProgressKey(_showTitle)) ??
            false;
        // Clearing episodes of an archived show says it isn't finished.
        if (!target && archived) await archive.unarchiveShow(_showTitle);
        unawaited(archive.evaluate(widget.series.name));
      }
    } finally {
      if (mounted) setState(() => _markingSeason = false);
    }
  }

  bool _watchArchived() {
    final key = showProgressKey(_showTitle);
    return ref.watch(archiveProvider
        .select((v) => v.valueOrNull?.shows.containsKey(key) ?? false));
  }

  /// Archive or un-archive by hand. Changes no episode's history, so unlike
  /// the watched editor it needs no mode to protect it.
  Future<void> _toggleArchived(bool archived, List<Episode> eps) async {
    final messenger = ScaffoldMessenger.of(context);
    final service = ref.read(archiveServiceProvider);
    final String message;
    if (archived) {
      await service.unarchiveShow(_showTitle);
      message = 'Moved out of your Archive.';
    } else {
      final knownLast = eps.fold(0, (int m, e) {
        final o = episodeOrdinal(e.season, e.episode);
        return o > m ? o : m;
      });
      final returns = await service.archiveShow(widget.series.name,
          knownLast: knownLast);
      message = returns
          ? 'Archived. It comes back when new episodes air.'
          : 'Archived. It stays there until you take it out.';
    }
    messenger
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        backgroundColor: Aurora.bgRaised,
        content: Text(message, style: const TextStyle(color: Aurora.text)),
      ));
  }

  /// The next episode to watch: an in-progress one (latest touched) first, else
  /// the first unwatched after the last watched. Null when nothing's started.
  Episode? _resumeEpisode(List<Episode> eps) {
    Episode? best;
    var bestTs = -1;
    for (final e in eps) {
      final p = _progFor(e);
      if (p != null &&
          !p.watched &&
          p.fraction > 0.02 &&
          p.fraction < 0.97 &&
          p.updatedAt > bestTs) {
        best = e;
        bestTs = p.updatedAt;
      }
    }
    if (best != null) return best;
    final sorted = [...eps]..sort((a, b) =>
        a.season != b.season ? a.season - b.season : a.episode - b.episode);
    var lastWatched = -1;
    for (var i = 0; i < sorted.length; i++) {
      if (_isWatched(sorted[i])) lastWatched = i;
    }
    if (lastWatched >= 0 && lastWatched < sorted.length - 1) {
      return sorted[lastWatched + 1];
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    final margin = Aurora.margin(context);
    final heroH = (size.height * 0.56).clamp(340.0, 600.0);

    final bundle = ref
        .watch(detailBundleProvider((title: widget.series.name, isShow: true)))
        .valueOrNull;
    final tmdbShow = bundle?.tmdb;
    final info = bundle?.omdb;
    final banner = tmdbShow?.backdrop ?? widget.series.logo;
    final overview = info?.plot ?? tmdbShow?.overview;
    final isFav = watchInMyList(ref, widget.series);

    final archived = _watchArchived();

    final seasonMeta = ref
        .watch(tmdbSeasonProvider((title: _showTitle, season: _season)))
        .valueOrNull;
    if (seasonMeta != null) {
      for (final e in seasonMeta.values) {
        _tmdb[(_season, e.number)] = e;
      }
    }

    final traktWatched =
        ref.watch(traktWatchedEpisodesProvider(_showTitle)).valueOrNull;
    // Fires exactly once — the moment Trakt's data transitions from "still
    // loading" to available (whether it's empty or not).
    final traktJustArrived = traktWatched != null && !_traktApplied;
    if (traktWatched != null) _traktWatched = traktWatched;

    return PopScope(
      // Back leaves the editor before it leaves the show.
      canPop: !_editingWatched,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _exitEditMode();
      },
      child: Scaffold(
        backgroundColor: Aurora.bg,
        body: CustomScrollView(
          controller: _scroll,
          slivers: [
            SliverToBoxAdapter(
              child: SizedBox(
                height: heroH,
                child: Stack(fit: StackFit.expand, children: [
                  _FadedImage(
                      url: banner,
                      width: size.width,
                      height: heroH,
                      title: _showTitle),
                  const DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.centerLeft,
                        end: Alignment.centerRight,
                        colors: [Color(0xC706070B), Color(0x0006070B)],
                        stops: [0.0, 0.6],
                      ),
                    ),
                  ),
                  Positioned(
                    top: 18,
                    left: margin - 8,
                    child: SafeArea(
                      child: AuroraIconButton(
                        icon: Icons.arrow_back_rounded,
                        tooltip: 'Back',
                        onPressed: () => Navigator.of(context).maybePop(),
                      ),
                    ),
                  ),
                  Positioned(
                    left: margin,
                    right: margin,
                    bottom: 24,
                    child: Builder(
                      builder: (context) {
                        final eps = _episodes ?? const <Episode>[];
                        final resume = eps.isEmpty ? null : _resumeEpisode(eps);
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Eyebrow(archived ? 'Series · Archived' : 'Series'),
                            const SizedBox(height: 8),
                            Text(_showTitle,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: Aurora.display.copyWith(fontSize: 36)),
                            const SizedBox(height: 12),
                            Row(children: [
                              RatingsStrip(
                                  info: info,
                                  fallbackRating: widget.series.rating),
                              const SizedBox(width: 14),
                              if (resume != null)
                                AuroraPillButton(
                                  label:
                                      'Resume S${resume.season} · E${resume.episode}',
                                  icon: Icons.play_arrow_rounded,
                                  primary: true,
                                  compact: true,
                                  onPressed: () => _play(eps, resume),
                                ),
                              const SizedBox(width: 10),
                              AuroraPillButton(
                                label: isFav ? 'In My List' : 'My List',
                                icon: isFav
                                    ? Icons.check_rounded
                                    : Icons.add_rounded,
                                compact: true,
                                onPressed: () =>
                                    setFavorite(ref, widget.series, !isFav),
                              ),
                            ]),
                            if (overview != null) ...[
                              const SizedBox(height: 12),
                              ConstrainedBox(
                                constraints:
                                    const BoxConstraints(maxWidth: 640),
                                child: Text(overview,
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis,
                                    style: Aurora.body),
                              ),
                            ],
                          ],
                        );
                      },
                    ),
                  ),
                ]),
              ),
            ),
            // The episode reel, virtualised.
            //
            // This whole section used to be ONE SliverToBoxAdapter holding a
            // Column of every episode in the season. A sliver adapter has no
            // viewport awareness, so a 26-episode season inflated 26 cards and
            // kicked off 26 still-image downloads-and-decodes the instant the
            // list resolved — off-screen ones included. Long-running shows and
            // anime seasons (100+ episodes in one "season") made that a decode
            // storm big enough to take the process down on a TV box. A
            // SliverList builds only what the viewport (plus cache extent)
            // actually needs.
            ..._episodeSlivers(margin, traktJustArrived),
          ],
        ),
      ),
    );
  }

  /// Leave edit mode. Also what Back does while it is on, so the first press
  /// returns you to the episode list rather than off the show entirely.
  void _exitEditMode() {
    if (_editingWatched) setState(() => _editingWatched = false);
  }

  /// Bring the resume episode into view and give it the remote.
  ///
  /// The walk itself lives in [auroraRevealAndFocus] — it is generic, and the
  /// reasons it has to page down before it can aim, and to follow the scroll
  /// through with a focus request, are written up there. What is local to this
  /// page is when it must NOT take the selection: the watched editor is the
  /// user working through the list, not resuming.
  void _revealResumeCard({double? fraction}) {
    auroraRevealAndFocus(
      controller: _scroll,
      target: _resumeCardKey,
      focus: _resumeFocus,
      alive: () => mounted && !_editingWatched,
      fraction: fraction,
    );
  }

  /// Everything below the hero: the season rail, the season toggle, and the
  /// episode cards as a real [SliverList].
  ///
  /// Returns slivers (not one widget) precisely so the episodes can virtualise
  /// — that is the whole point of hoisting the episode future into state.
  List<Widget> _episodeSlivers(double margin, bool traktJustArrived) {
    if (_episodesError != null) {
      return [
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.all(margin),
            child: Text('Could not load episodes: $_episodesError',
                style: const TextStyle(color: Aurora.textDim)),
          ),
        ),
      ];
    }
    final eps = _episodes;
    if (eps == null) {
      return [
        const SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.all(48),
            child: Center(
                child: SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(strokeWidth: 2))),
          ),
        ),
      ];
    }
    if (eps.isEmpty) {
      return [
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.all(margin),
            child: const Text('No episodes found for this series.',
                style: TextStyle(color: Aurora.textFaint)),
          ),
        ),
      ];
    }

    final seasons = eps.map((e) => e.season).toSet().toList()..sort();

    // Jump to the resume episode's season on first load, then once more when
    // Trakt's watched-episodes data lands (it's a network call — without this
    // second pass, a show watched via Trakt on another device could lock onto
    // the wrong season/episode using only-local progress from the very first
    // frame, before Trakt had a chance to say otherwise).
    final resume = _resumeEpisode(eps);
    if (!_seasonChosen || (traktJustArrived && !_userPickedSeason)) {
      _seasonChosen = true;
      if (traktJustArrived) {
        _traktApplied = true;
        // Re-targets the scroll AND the selection: the corrected episode is
        // the one the remote should be sitting on.
        _scrolledToResume = false;
      }
      _season = resume?.season ?? seasons.first;
    }
    if (!seasons.contains(_season)) _season = seasons.first;
    final inSeason = eps.where((e) => e.season == _season).toList();

    // Scroll to the resume card once, if it's in this season. The episode's
    // own place in the season is handed to the walk as its aim — a 24-episode
    // season lands in one jump instead of several, and a 100-episode one
    // instead of a dozen.
    final resumeHere = resume != null && resume.season == _season;
    if (!_scrolledToResume && resumeHere) {
      _scrolledToResume = true;
      final at = inSeason.indexWhere((e) => e.episode == resume.episode);
      _revealResumeCard(
        fraction: (at > 0 && inSeason.length > 1) ? at / inSeason.length : null,
      );
    }

    // A season is "watched" when every one of its episodes is — locally or on
    // Trakt. Drives the check on the season chips.
    final watchedSeasons = <int>{
      for (final s in seasons)
        if (eps.where((e) => e.season == s).every(_isWatched)) s,
    };
    final seasonWatched = watchedSeasons.contains(_season);

    // Centre the episode column rather than hugging the left edge — it reads
    // as a deliberate, focused reel on wide TV screens.
    Widget centred(Widget child) => Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 860),
            child: child,
          ),
        );

    final archived = _watchArchived();
    final compact = Aurora.isCompact(context);
    // A compact row draws its own 6px touch inset (so the focus/press wash
    // isn't flush against the text), so the sliver gives back the same 6 —
    // which lands episode text on exactly the page gutter the season rail and
    // the hero copy use. Without this the list sat one card-padding further
    // in than everything above it, which is the "too much margin" look.
    final listMargin = compact ? margin - 6 : margin;

    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.fromLTRB(margin, 14, margin, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _SeasonRail(
                seasons: seasons,
                selected: _season,
                watchedSeasons: watchedSeasons,
                onPick: (s) => setState(() {
                  _season = s;
                  _scrolledToResume = true; // manual pick — don't yank
                  _userPickedSeason = true; // and never auto-repick
                }),
              ),
              const SizedBox(height: 12),
              _editingWatched
                  ? _WatchedEditBar(
                      season: _season,
                      seasonWatched: seasonWatched,
                      busy: _markingSeason,
                      onToggleSeason: () =>
                          _toggleSeasonWatched(inSeason, _season),
                      onDone: _exitEditMode,
                    )
                  // View mode carries no mutating control at all. This only
                  // changes what a tap MEANS; it cannot change any history.
                  : Wrap(spacing: 10, runSpacing: 10, children: [
                      AuroraPillButton(
                        label: 'Edit watched',
                        icon: Icons.checklist_rounded,
                        compact: true,
                        onPressed: () => setState(() => _editingWatched = true),
                      ),
                      AuroraPillButton(
                        label: archived ? 'Archived' : 'Archive',
                        icon: archived
                            ? Icons.inventory_2_rounded
                            : Icons.inventory_2_outlined,
                        compact: true,
                        onPressed: () => _toggleArchived(archived, eps),
                      ),
                    ]),
              const SizedBox(height: 16),
            ],
          ),
        ),
      ),
      SliverPadding(
        padding: EdgeInsets.symmetric(horizontal: listMargin),
        sliver: SliverList(
          delegate: SliverChildBuilderDelegate(
            (context, i) {
              final ep = inSeason[i];
              final isResume = resume != null &&
                  ep.season == resume.season &&
                  ep.episode == resume.episode;
              return centred(_EpisodeCard(
                key: isResume
                    ? _resumeCardKey
                    : ValueKey('ep-${ep.season}-${ep.episode}'),
                // Owned by the state, so the reveal walk can focus this card
                // once it has been scrolled into view — see
                // [_revealResumeCard].
                focusNode: isResume ? _resumeFocus : null,
                episode: ep,
                meta: _tmdb[(ep.season, ep.episode)],
                title: _titleFor(ep),
                fallbackArt: widget.series.logo,
                progress: _progFor(ep),
                watched: _isWatched(ep),
                isResume: isResume,
                compact: compact,
                isLast: i == inSeason.length - 1,
                downloadAction: (downloadsSupported && !_editingWatched)
                    ? _EpisodeDownloadButton(
                        showName: widget.series.name,
                        episode: ep,
                        episodeTitle: _titleFor(ep),
                        // Saved alongside the file so the offline library can
                        // group this under its show, with a poster, without a
                        // network. The SHOW poster deliberately, not the
                        // episode still: the offline screen browses by show.
                        meta: DownloadMeta(
                          posterUrl: showPoster,
                          year: showYear,
                          overview: _tmdb[(ep.season, ep.episode)]?.overview ??
                              ep.plot,
                          runtimeSecs: ep.durationSecs,
                        ),
                      )
                    : null,
                editing: _editingWatched,
                // In edit mode the primary action toggles instead of playing,
                // and the card says so — the meaning of a press is never
                // ambiguous.
                onPlay: _editingWatched
                    ? () => _toggleEpisodeWatched(ep)
                    : () => _play(eps, ep),
              ));
            },
            childCount: inSeason.length,
            // Cards are a fixed height, so the viewport can index straight to
            // the resume episode instead of walking every card to find it.
            findChildIndexCallback: (key) {
              if (key is! ValueKey<String>) return null;
              final i = inSeason.indexWhere(
                  (e) => key.value == 'ep-${e.season}-${e.episode}');
              return i < 0 ? null : i;
            },
          ),
        ),
      ),
      SliverToBoxAdapter(child: SizedBox(height: Aurora.bottomPad(context))),
    ];
  }
}

/// Backdrop with a ShaderMask fade so its bottom dissolves into the page —
/// no hard seam where the artwork ends.
class _FadedImage extends StatelessWidget {
  const _FadedImage({
    required this.url,
    required this.width,
    required this.height,
    required this.title,
  });
  final String? url;
  final double width;
  final double height;
  final String title;

  @override
  Widget build(BuildContext context) {
    return ShaderMask(
      shaderCallback: (rect) => const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Colors.white, Colors.white, Colors.transparent],
        stops: [0.0, 0.55, 0.98],
      ).createShader(rect),
      blendMode: BlendMode.dstIn,
      child: AuroraImage(
        url: url,
        width: width,
        height: height,
        radius: 0,
        fallbackText: title,
      ),
    );
  }
}

/// The editing-watched-status bar.
///
/// Deliberately loud: a tinted strip with an explicit "Editing watched status"
/// label, so there is never a moment where a press means something other than
/// what the screen appears to offer. It carries the season-wide shortcut —
/// which is where a bulk action belongs, behind a mode you chose — and the way
/// out.
class _WatchedEditBar extends StatelessWidget {
  const _WatchedEditBar({
    required this.season,
    required this.seasonWatched,
    required this.busy,
    required this.onToggleSeason,
    required this.onDone,
  });

  final int season;
  final bool seasonWatched;
  final bool busy;
  final VoidCallback onToggleSeason;
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
      decoration: BoxDecoration(
        color: Aurora.accent.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Aurora.accent.withValues(alpha: 0.35)),
      ),
      child: Wrap(
        spacing: 10,
        runSpacing: 10,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          const Icon(Icons.checklist_rounded, size: 18, color: Aurora.accent),
          Text(
            busy ? 'Updating…' : 'Editing watched status',
            style: const TextStyle(
                fontWeight: FontWeight.w700,
                fontSize: 13.5,
                color: Aurora.accent),
          ),
          const Text('Pick episodes to tick or untick.',
              style: TextStyle(fontSize: 12.5, color: Aurora.textDim)),
          AuroraPillButton(
            label:
                seasonWatched ? 'Clear season $season' : 'Mark season $season',
            icon: seasonWatched
                ? Icons.remove_done_rounded
                : Icons.done_all_rounded,
            compact: true,
            // A no-op while a write is in flight, rather than a disabled
            // button: on a remote, a control that vanishes from the focus
            // order mid-press strands the user.
            onPressed: busy ? () {} : onToggleSeason,
          ),
          AuroraPillButton(
            label: 'Done',
            icon: Icons.check_rounded,
            primary: true,
            compact: true,
            onPressed: onDone,
          ),
        ],
      ),
    );
  }
}

class _SeasonRail extends StatelessWidget {
  const _SeasonRail({
    required this.seasons,
    required this.selected,
    required this.onPick,
    this.watchedSeasons = const {},
  });
  final List<int> seasons;
  final int selected;
  final ValueChanged<int> onPick;

  /// Seasons whose every episode is watched — chip gets a check.
  final Set<int> watchedSeasons;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 42,
      child: FocusTraversalGroup(
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          clipBehavior: Clip.none,
          itemCount: seasons.length,
          separatorBuilder: (_, __) => const SizedBox(width: 8),
          itemBuilder: (context, i) {
            final s = seasons[i];
            final sel = s == selected;
            final done = watchedSeasons.contains(s);
            return AuroraFocusable(
              ring: false,
              scale: 1.0,
              autofocus: sel,
              onActivate: () => onPick(s),
              builder: (context, focused) => AnimatedContainer(
                duration: Aurora.fast,
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                decoration: BoxDecoration(
                  color: focused
                      ? Colors.white
                      : (sel ? Aurora.glassHi : Aurora.glass),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: Aurora.hairline),
                ),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  if (done) ...[
                    Icon(Icons.check_rounded,
                        size: 14, color: focused ? Aurora.bg : Aurora.good),
                    const SizedBox(width: 4),
                  ],
                  Text('Season $s',
                      style: TextStyle(
                          fontSize: 13,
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
    );
  }
}

/// One episode: 16:9 still with seen/resume treatment, canonical name,
/// rating and a two-line synopsis.
class _EpisodeCard extends StatelessWidget {
  const _EpisodeCard({
    super.key,
    required this.episode,
    required this.meta,
    required this.title,
    required this.fallbackArt,
    required this.progress,
    required this.watched,
    required this.isResume,
    required this.onPlay,
    this.focusNode,
    this.compact = false,
    this.isLast = false,
    this.editing = false,
    this.downloadAction,
  });

  /// Supplied for the up-next episode only: the page keeps that node so it can
  /// hand the remote to this card once it has been scrolled into view.
  final FocusNode? focusNode;

  /// Phone-class layout: no card. A card needs its own padding, its own
  /// border and a gutter between it and the page — roughly 60px of a ~320px
  /// line spent on chrome, which is why the title row had nothing left and
  /// the WATCHED pill pushed it into a RenderFlex overflow. Compact drops the
  /// surface entirely and lets the rows sit on the page, separated by a
  /// hairline, the way a phone list should read.
  final bool compact;

  /// Suppresses the trailing hairline on the final compact row, so the list
  /// ends rather than trailing off.
  final bool isLast;

  /// Edit mode: the card shows a checkbox and [onPlay] toggles watched instead
  /// of starting playback. The visual change is the point — a control whose
  /// meaning silently changed would be worse than the button it replaced.
  final bool editing;

  /// Offline affordance (macOS / iOS / Windows): null hides it entirely.
  final Widget? downloadAction;

  final Episode episode;
  final TmdbEpisode? meta;
  final String title;
  final String? fallbackArt;
  final ({double fraction, bool watched, int updatedAt})? progress;

  /// Seen — from local progress *or* Trakt history.
  final bool watched;
  final bool isResume;
  final VoidCallback onPlay;

  @override
  Widget build(BuildContext context) {
    final frac = progress?.fraction ?? 0;
    final inProgress = !watched && frac > 0.02 && frac < 0.97;

    return AuroraFocusable(
      radius: compact ? 12 : 16,
      // A borderless full-width row has nothing to scale against — growing it
      // just nudges the text off the gutter it shares with the rest of the
      // page. Only the card gets the lift.
      scale: compact ? 1.0 : 1.015,
      focusNode: focusNode,
      // Don't yank focus to the resume episode while editing — the user is
      // working through the list, not resuming.
      //
      // Autofocus alone never landed here: the season chips build first and a
      // scope only ever grants ONE autofocus, so this request was dropped
      // every time. It stays as the cheap path for a resume episode that is
      // already on screen; [_AuroraSeriesScreenState._revealResumeCard] is
      // what actually delivers focus after the page scrolls.
      autofocus: isResume && !editing,
      onActivate: onPlay,
      builder: (context, focused) => compact
          ? _compactRow(context, focused, frac, inProgress)
          : _card(context, focused, frac, inProgress),
    );
  }

  /// The still, with every overlay it can carry: the watched dim + check, the
  /// focus play affordance, and the resume progress bar. Shared by both
  /// layouts so a phone and a TV never disagree about what an episode looks
  /// like — only about how much room it gets.
  Widget _still(
    BuildContext context, {
    required bool focused,
    required double width,
    required double height,
    required double radius,
    required double frac,
    required bool inProgress,
  }) {
    final art = meta?.still ?? episode.still ?? fallbackArt;
    return Stack(children: [
      Opacity(
        opacity: watched ? 0.55 : 1,
        child: AuroraImage(
          url: art,
          width: width,
          height: height,
          radius: radius,
          fallbackText: title,
        ),
      ),
      // Watched check, centred on the still (local progress OR Trakt).
      // Fades out while focused so the play affordance below reads.
      if (watched)
        Positioned.fill(
          child: AnimatedOpacity(
            opacity: focused ? 0 : 1,
            duration: Aurora.fast,
            child: CenterSeenBadge(size: compact ? 26 : 38),
          ),
        ),
      // Play affordance on focus.
      Positioned.fill(
        child: AnimatedOpacity(
          opacity: focused ? 1 : 0,
          duration: Aurora.fast,
          child: Container(
            decoration: BoxDecoration(
              color: const Color(0x59000000),
              borderRadius: BorderRadius.circular(radius),
            ),
            child: Icon(Icons.play_circle_fill_rounded,
                color: Colors.white, size: compact ? 30 : 42),
          ),
        ),
      ),
      // Resume progress overlay along the bottom of the still. Compact has no
      // room for the "42% watched" caption inside a ~78px-tall thumbnail, so
      // it keeps the bar and moves the number to the meta line.
      if (inProgress)
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: Container(
            decoration: BoxDecoration(
              borderRadius:
                  BorderRadius.vertical(bottom: Radius.circular(radius)),
              gradient: const LinearGradient(
                begin: Alignment.bottomCenter,
                end: Alignment.topCenter,
                colors: [Color(0xCC000000), Color(0x00000000)],
              ),
            ),
            padding: compact
                ? const EdgeInsets.fromLTRB(6, 12, 6, 5)
                : const EdgeInsets.fromLTRB(8, 10, 8, 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!compact) ...[
                  Text('${(frac * 100).round()}% watched',
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                          fontWeight: FontWeight.w700)),
                  const SizedBox(height: 4),
                ],
                ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: SizedBox(
                    height: 3,
                    child: Stack(children: [
                      Container(color: const Color(0x40FFFFFF)),
                      // heightFactor: 1 is load-bearing. A Stack hands its
                      // non-positioned children LOOSE constraints, a
                      // FractionallySizedBox only tightens the axis it was
                      // given a factor for, and a childless DecoratedBox
                      // collapses to the smallest size it is allowed — so
                      // this bar laid out at the right width and ZERO pixels
                      // tall, and the resume progress never showed at all.
                      FractionallySizedBox(
                        widthFactor: frac,
                        heightFactor: 1,
                        child: const DecoratedBox(
                            decoration:
                                BoxDecoration(gradient: Aurora.gradient)),
                      ),
                    ]),
                  ),
                ),
              ],
            ),
          ),
        ),
    ]);
  }

  /// Status / rating / runtime, as a [Wrap]. A Row here is what overflowed:
  /// its children are intrinsically sized, so on a narrow line they simply
  /// run off the end. A Wrap cannot — worst case it takes a second line.
  Widget _metaLine(double frac, bool inProgress, {required bool compact}) {
    final rating = meta?.rating;
    final mins = episode.durationSecs == null
        ? null
        : '${(episode.durationSecs! / 60).round()} min';
    final bits = <Widget>[
      if (isResume)
        Text(
          inProgress ? 'Continue · ${(frac * 100).round()}%' : 'Up next',
          style: const TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              color: Aurora.accent),
        )
      else if (watched)
        const Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.check_rounded, size: 13, color: Aurora.good),
          SizedBox(width: 4),
          Text('Watched',
              style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: Aurora.good)),
        ])
      else if (inProgress)
        Text('${(frac * 100).round()}% watched',
            style: const TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: Aurora.textDim)),
      if (compact && rating != null && rating > 0) ImdbChip(rating),
      if (mins != null) Text(mins, style: Aurora.caption),
    ];
    if (bits.isEmpty) return const SizedBox.shrink();
    return Wrap(
      spacing: 10,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: bits,
    );
  }

  /// Phone layout: still + title on one line, description full-width beneath
  /// it. Giving the description the whole row instead of the ~130px left over
  /// beside the thumbnail is the difference between two readable lines and
  /// two words and an ellipsis.
  Widget _compactRow(
      BuildContext context, bool focused, double frac, bool inProgress) {
    final overview = meta?.overview ?? episode.plot;
    final w = MediaQuery.sizeOf(context).width;
    final thumbW = (w * 0.30).clamp(104.0, 148.0);
    final thumbH = thumbW * 9 / 16;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AnimatedContainer(
          duration: Aurora.fast,
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 6),
          decoration: BoxDecoration(
            color: focused ? Aurora.glassHi : Colors.transparent,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (editing) ...[
                  Icon(
                    watched
                        ? Icons.check_box_rounded
                        : Icons.check_box_outline_blank_rounded,
                    size: 22,
                    color: watched ? Aurora.accent : Aurora.textDim,
                  ),
                  const SizedBox(width: 10),
                ],
                _still(context,
                    focused: focused,
                    width: thumbW,
                    height: thumbH,
                    radius: 8,
                    frac: frac,
                    inProgress: inProgress),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(children: [
                        if (isResume) ...[
                          const Icon(Icons.play_arrow_rounded,
                              size: 15, color: Aurora.accent),
                          const SizedBox(width: 3),
                        ],
                        // The ONLY thing on this line besides the resume
                        // caret. Everything that used to crowd it — the IMDb
                        // chip, the WATCHED pill, the download button — has
                        // moved somewhere that cannot squeeze the title.
                        Expanded(
                          child: Text(
                            'E${episode.episode} · $title',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 14,
                                height: 1.25,
                                color: watched ? Aurora.textDim : Aurora.text),
                          ),
                        ),
                      ]),
                      const SizedBox(height: 5),
                      _metaLine(frac, inProgress, compact: true),
                    ],
                  ),
                ),
                if (downloadAction != null) ...[
                  const SizedBox(width: 6),
                  downloadAction!,
                ],
              ]),
              if (overview != null && overview.trim().isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  overview,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 12.5, height: 1.4, color: Aurora.textDim),
                ),
              ],
            ],
          ),
        ),
        if (!isLast)
          Container(
            height: 1,
            margin: const EdgeInsets.symmetric(horizontal: 6),
            color: Aurora.hairline,
          ),
      ],
    );
  }

  /// The 10-foot / tablet layout, unchanged: a glass card with the copy beside
  /// the still. There is room for it there.
  Widget _card(
      BuildContext context, bool focused, double frac, bool inProgress) {
    final overview = meta?.overview ?? episode.plot;
    final rating = meta?.rating;

    return AnimatedContainer(
      duration: Aurora.fast,
      margin: const EdgeInsets.symmetric(vertical: 5),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: focused ? Aurora.glassHi : Aurora.glass,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
            color: isResume && !focused
                ? const Color(0x554CC2FF)
                : Aurora.hairline),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (editing) ...[
          Icon(
            watched
                ? Icons.check_box_rounded
                : Icons.check_box_outline_blank_rounded,
            size: 24,
            color: watched ? Aurora.accent : Aurora.textDim,
          ),
          const SizedBox(width: 12),
        ],
        _still(context,
            focused: focused,
            width: 196,
            height: 110,
            radius: 10,
            frac: frac,
            inProgress: inProgress),
        const SizedBox(width: 16),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(height: 2),
              Row(children: [
                if (isResume) ...[
                  const Icon(Icons.play_arrow_rounded,
                      size: 16, color: Aurora.accent),
                  const SizedBox(width: 3),
                ],
                Expanded(
                  child: Text(
                    'E${episode.episode} · $title',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 14.5,
                        color: watched ? Aurora.textDim : Aurora.text),
                  ),
                ),
                if (rating != null && rating > 0) ...[
                  const SizedBox(width: 8),
                  ImdbChip(rating),
                ],
                // Explicit "WATCHED" pill right in the title row — the
                // thumbnail's dim+check treatment is easy to miss while
                // scanning a season, this reads unmistakably at a glance.
                if (watched && !isResume) ...[
                  const SizedBox(width: 8),
                  const _WatchedPill(),
                ],
                if (downloadAction != null) ...[
                  const SizedBox(width: 6),
                  downloadAction!,
                ],
              ]),
              const SizedBox(height: 4),
              _metaLine(frac, inProgress, compact: false),
              const SizedBox(height: 6),
              if (overview != null)
                Text(
                  overview,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 12.5, height: 1.45, color: Aurora.textDim),
                ),
            ],
          ),
        ),
      ]),
    );
  }
}

/// Per-episode offline toggle: download → live progress ring → done check.
/// Errors and pause/delete are managed on the Downloads screen; this stays a
/// one-tap affordance.
class _EpisodeDownloadButton extends ConsumerWidget {
  const _EpisodeDownloadButton({
    required this.showName,
    required this.episode,
    required this.episodeTitle,
    this.meta = const DownloadMeta(),
  });

  final String showName;
  final Episode episode;
  final String episodeTitle;
  final DownloadMeta meta;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final key =
        episodeKey(cleanTitle(showName).title, episode.season, episode.episode);
    final t = ref.watch(downloadForKeyProvider(key));
    final status = t?.status;
    final icon = switch (status) {
      null => Icons.download_for_offline_outlined,
      DownloadStatus.done => Icons.download_done_rounded,
      DownloadStatus.error => Icons.refresh_rounded,
      DownloadStatus.paused => Icons.play_arrow_rounded,
      _ => null, // progress ring instead
    };
    return SizedBox(
      width: 30,
      height: 30,
      child: icon == null
          ? Padding(
              padding: const EdgeInsets.all(6),
              child: CircularProgressIndicator(
                  strokeWidth: 2.2, value: t?.fraction, color: Aurora.accent),
            )
          : IconButton(
              padding: EdgeInsets.zero,
              iconSize: 20,
              color:
                  status == DownloadStatus.done ? Aurora.good : Aurora.textDim,
              tooltip: switch (status) {
                null => 'Download episode',
                DownloadStatus.done => 'Downloaded',
                DownloadStatus.error => 'Retry download',
                _ => 'Resume download',
              },
              icon: Icon(icon),
              onPressed: () async {
                final messenger = ScaffoldMessenger.of(context);
                switch (status) {
                  case null:
                    final msg = await startEpisodeDownload(
                      ref,
                      showName: showName,
                      episodeTitle: episodeTitle,
                      season: episode.season,
                      episode: episode.episode,
                      iptvUrl: episode.url.isNotEmpty ? episode.url : null,
                      meta: meta,
                    );
                    messenger.showSnackBar(SnackBar(
                        backgroundColor: Aurora.bgRaised,
                        content: Text(msg,
                            style: const TextStyle(color: Aurora.text))));
                  case DownloadStatus.error:
                    await retryDownload(ref, t!);
                  case DownloadStatus.paused:
                    await ref
                        .read(downloadManagerProvider.notifier)
                        .resume(t!.key);
                  default:
                    messenger.showSnackBar(const SnackBar(
                        backgroundColor: Aurora.bgRaised,
                        content: Text('Saved for offline.',
                            style: TextStyle(color: Aurora.text))));
                }
              },
            ),
    );
  }
}

/// Small, unmistakable "WATCHED" tag for the episode title row.
class _WatchedPill extends StatelessWidget {
  const _WatchedPill();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: Aurora.good.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: Aurora.good.withValues(alpha: 0.4)),
      ),
      child: const Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.check_rounded, size: 11, color: Aurora.good),
        SizedBox(width: 3),
        Text('WATCHED',
            style: TextStyle(
                fontSize: 9.5,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.4,
                color: Aurora.good)),
      ]),
    );
  }
}

/// Test-only handle on one episode row.
///
/// The phone layout overflowed for months — a Row of intrinsically-sized
/// chips (IMDb, WATCHED, download) on a ~320px line has no give, and it fails
/// at layout time, which no analyzer run catches. This seam lets
/// `test/episode_row_layout_test.dart` put the real widget under real phone
/// constraints instead of a hand-copied approximation of it.
@visibleForTesting
Widget debugEpisodeRow({
  required Episode episode,
  TmdbEpisode? meta,
  required String title,
  String? fallbackArt,
  ({double fraction, bool watched, int updatedAt})? progress,
  bool watched = false,
  bool isResume = false,
  bool compact = false,
  bool isLast = false,
  bool editing = false,
  Widget? downloadAction,
}) =>
    _EpisodeCard(
      episode: episode,
      meta: meta,
      title: title,
      fallbackArt: fallbackArt,
      progress: progress,
      watched: watched,
      isResume: isResume,
      compact: compact,
      isLast: isLast,
      editing: editing,
      downloadAction: downloadAction,
      onPlay: _noop,
    );

void _noop() {}
