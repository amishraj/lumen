import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/models/models.dart';
import '../data/sources/tmdb_service.dart';
import '../data/sources/trakt_service.dart';
import '../shared/title_utils.dart';
import 'archive.dart';
import 'connectivity.dart';
import 'providers.dart';

/// Upcoming episodes: which of *your* shows have something announced, and
/// when.
///
/// Three layers, deliberately separate:
///  * [trackedShowsProvider] — whose schedule we care about: every show you
///    have watched, saved to My List or your Trakt watchlist, or archived;
///  * [ShowSchedule] — what TMDB says is coming for one show, persisted so the
///    page paints instantly and still works offline;
///  * [upcomingProvider] — the two joined, sorted by air date.
///
/// Air dates are calendar days, not instants. TMDB publishes no time or zone,
/// so a date is only ever compared against the device's own calendar day.

// ---------------------------------------------------------------------------
// Dates
// ---------------------------------------------------------------------------

/// `2027-01-14` → that calendar day. Null for anything else, including the
/// empty string TMDB uses for "not announced".
DateTime? parseAirDate(String? raw) {
  final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})').firstMatch(raw ?? '');
  if (m == null) return null;
  return DateTime(
      int.parse(m.group(1)!), int.parse(m.group(2)!), int.parse(m.group(3)!));
}

String _isoDay(DateTime d) => '${d.year.toString().padLeft(4, '0')}-'
    '${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// Whole calendar days from [today] to [date]. Computed in UTC so a clock
/// change in between can't turn "tomorrow" into "today".
int daysUntil(DateTime date, DateTime today) =>
    DateTime.utc(date.year, date.month, date.day)
        .difference(DateTime.utc(today.year, today.month, today.day))
        .inDays;

const _months = [
  'January', 'February', 'March', 'April', 'May', 'June', 'July', //
  'August', 'September', 'October', 'November', 'December',
];
const _weekdays = [
  'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', //
  'Sunday',
];

/// The date as a card says it: "Today", "Tomorrow", "Friday", "Jan 14".
String airDayLabel(DateTime? date, DateTime today) {
  if (date == null) return 'Date not announced';
  final days = daysUntil(date, today);
  if (days == 0) return 'Today';
  if (days == 1) return 'Tomorrow';
  if (days > 1 && days < 7) return _weekdays[date.weekday - 1];
  final short = '${_months[date.month - 1].substring(0, 3)} ${date.day}';
  // "Jan 4" is unambiguous a week out on New Year's Eve; a year away it isn't.
  return days > 300 ? '$short, ${date.year}' : short;
}

/// The heading a date files under on the Upcoming page.
String airSectionLabel(DateTime? date, DateTime today) {
  if (date == null) return 'Date not announced';
  final days = daysUntil(date, today);
  if (days == 0) return 'Today';
  if (days == 1) return 'Tomorrow';
  if (days < 7) return 'This week';
  if (date.year == today.year && date.month == today.month) {
    return 'Later this month';
  }
  final month = _months[date.month - 1];
  return date.year == today.year ? month : '$month ${date.year}';
}

// ---------------------------------------------------------------------------
// Tracked shows
// ---------------------------------------------------------------------------

/// One show whose schedule is worth following, and why.
class TrackedShow {
  /// Portable identity, `show:<titleKey>` — the key favorites, archive and
  /// dismissals already use.
  final String key;

  /// The best name available for looking the show up. Carries the year when a
  /// source knew it, which is what tells remakes apart.
  final String title;
  final bool favorite;
  final bool archived;
  const TrackedShow({
    required this.key,
    required this.title,
    this.favorite = false,
    this.archived = false,
  });
}

/// Union every place a show can be "yours" into one entry per title.
///
/// Favorites come first: their schedules are fetched first, so on a cold cache
/// the shows you care about most fill in before a long Trakt history does.
List<TrackedShow> buildTrackedShows({
  required Set<String> favoriteKeys,
  required Map<String, ({double fraction, bool watched, int updatedAt})>
      progress,
  required Set<String> archivedKeys,
  List<TraktItem> watchlist = const [],
  List<TraktItem> watchedShows = const [],
  String? Function(String title)? libraryName,
}) {
  const prefix = 'show:';
  final names = <String, String>{};
  final activity = <String, int>{};
  void touch(String key, int at) {
    if (key.length <= prefix.length) return; // no identity survived cleaning
    final prev = activity[key];
    if (prev == null || at > prev) activity[key] = at;
  }

  for (final k in favoriteKeys) {
    if (k.startsWith(prefix)) touch(k, 0);
  }
  for (final k in archivedKeys) {
    if (k.startsWith(prefix)) touch(k, 0);
  }
  progress.forEach((k, p) {
    // Archive markers share this table; [archivedKeys] already speaks for them.
    if (k.startsWith('arc:') || k.startsWith('movie:')) return;
    // A stream opened and closed straight away is not a show being watched.
    if (!p.watched && p.fraction <= 0.02) return;
    if (k.startsWith(prefix)) return touch(k, p.updatedAt);
    final bar = k.lastIndexOf('|');
    if (bar > 0) touch('$prefix${k.substring(0, bar)}', p.updatedAt);
  });
  for (final it in [...watchlist, ...watchedShows]) {
    if (it.type != 'show') continue;
    final key = showProgressKey(it.title);
    touch(key, 0);
    names.putIfAbsent(
        key, () => it.year == null ? it.title : '${it.title} (${it.year})');
  }

  final out = [
    for (final key in activity.keys)
      TrackedShow(
        key: key,
        title: names[key] ??
            libraryName?.call(key.substring(prefix.length)) ??
            titleCase(key.substring(prefix.length)),
        favorite: favoriteKeys.contains(key),
        archived: archivedKeys.contains(key),
      ),
  ];
  out.sort((a, b) {
    if (a.favorite != b.favorite) return a.favorite ? -1 : 1;
    final at = activity[b.key]!.compareTo(activity[a.key]!);
    return at != 0 ? at : a.key.compareTo(b.key);
  });
  return out;
}

/// Shows with any play on Trakt. Follows the watchlist provider because the
/// app-open Trakt refresh rewrites both snapshots and invalidates that one.
final _traktWatchedShowsProvider = FutureProvider<List<TraktItem>>((ref) async {
  ref.watch(traktWatchlistProvider);
  if (!await ref.watch(traktConnectedProvider.future)) return [];
  final svc = await ref.watch(traktServiceProvider.future);
  return svc.watchedShows();
});

final trackedShowsProvider = FutureProvider<List<TrackedShow>>((ref) async {
  final repo = await ref.watch(repositoryProvider.future);
  final favorites = await ref.watch(favoriteKeysProvider.future);
  final archive = await ref.watch(archiveProvider.future);
  // Every "back from playback" path invalidates this one, which is what makes
  // a show you just started appear here. NOT episodeProgressProvider: that is
  // autoDispose so the player re-reads it on each open, and a permanent
  // listener here would pin it stale.
  await ref.watch(recentlyWatchedProvider.future);
  // valueOrNull: Trakt and the title index refine the list when they land;
  // neither may hold back what this device already knows.
  final watchlist = ref.watch(traktWatchlistProvider).valueOrNull;
  final watched = ref.watch(_traktWatchedShowsProvider).valueOrNull;
  final idx = ref.watch(titleIndexProvider).valueOrNull;
  return buildTrackedShows(
    favoriteKeys: favorites,
    progress: await repo.db.episodeProgressAll(),
    archivedKeys: archive.shows.keys.toSet(),
    watchlist: watchlist ?? const [],
    watchedShows: watched ?? const [],
    libraryName: (t) => idx?.match(t, kind: StreamKind.series)?.name,
  );
});

// ---------------------------------------------------------------------------
// Schedules
// ---------------------------------------------------------------------------

/// One announced episode.
class ScheduledEpisode {
  final int season;
  final int episode;
  final String? name;
  final DateTime date;
  const ScheduledEpisode({
    required this.season,
    required this.episode,
    required this.date,
    this.name,
  });

  List<Object?> toJson() => [season, episode, _isoDay(date), name];

  static ScheduledEpisode? fromJson(Object? j) {
    if (j is! List || j.length < 4) return null;
    final date = parseAirDate('${j[2]}');
    if (date == null) return null;
    return ScheduledEpisode(
        season: j[0] as int,
        episode: j[1] as int,
        date: date,
        name: j[3] as String?);
  }
}

/// Everything TMDB has announced for one show, as of [checkedAt].
class ShowSchedule {
  final String title;
  final String? poster;
  final String? backdrop;

  /// Ended or cancelled — checked rarely, but still checked: revivals happen.
  final bool ended;
  final List<ScheduledEpisode> episodes;

  /// A season that has been announced with no episode dates yet.
  final int? undatedSeason;
  final int checkedAt;

  const ShowSchedule({
    required this.title,
    this.poster,
    this.backdrop,
    this.ended = false,
    this.episodes = const [],
    this.undatedSeason,
    required this.checkedAt,
  });

  /// Is it time to ask TMDB again? Dates move most when something is actually
  /// scheduled, so those are re-read twice a day; a finished show costs one
  /// request a fortnight. This is what keeps a several-hundred-show Trakt
  /// history affordable.
  bool isDue(int nowMs) {
    final Duration every;
    if (ended) {
      every = const Duration(days: 14);
    } else if (episodes.isEmpty && undatedSeason == null) {
      every = const Duration(days: 1);
    } else {
      every = const Duration(hours: 12);
    }
    return nowMs - checkedAt >= every.inMilliseconds;
  }

  Map<String, Object?> toJson() => {
        't': title,
        if (poster != null) 'p': poster,
        if (backdrop != null) 'b': backdrop,
        if (ended) 'x': 1,
        if (undatedSeason != null) 'u': undatedSeason,
        if (episodes.isNotEmpty) 'e': [for (final e in episodes) e.toJson()],
        'at': checkedAt,
      };

  factory ShowSchedule.fromJson(Map<String, dynamic> j) => ShowSchedule(
        title: '${j['t']}',
        poster: j['p'] as String?,
        backdrop: j['b'] as String?,
        ended: j['x'] == 1,
        undatedSeason: j['u'] as int?,
        episodes: [
          for (final e in (j['e'] as List? ?? const []))
            if (ScheduledEpisode.fromJson(e) case final ep?) ep,
        ],
        checkedAt: j['at'] as int,
      );
}

/// Persisted schedules, local to this device (each one can re-derive it).
const kUpcomingCacheKey = 'upcoming:schedules';

Map<String, ShowSchedule> decodeSchedules(String? raw) {
  if (raw == null || raw.isEmpty) return {};
  try {
    return (jsonDecode(raw) as Map<String, dynamic>).map((k, v) =>
        MapEntry(k, ShowSchedule.fromJson(v as Map<String, dynamic>)));
  } catch (_) {
    return {}; // corrupt — every show is simply due again
  }
}

String encodeSchedules(Map<String, ShowSchedule> s) =>
    jsonEncode(s.map((k, v) => MapEntry(k, v.toJson())));

// ---------------------------------------------------------------------------
// What the UI renders
// ---------------------------------------------------------------------------

/// One line of the schedule: a show, a day, and what lands on it. A season
/// that drops all at once is one entry, not ten.
class UpcomingEntry {
  final TrackedShow show;
  final String title;
  final String? poster;
  final String? backdrop;
  final int season;

  /// Empty when only the season is announced.
  final List<ScheduledEpisode> episodes;
  final DateTime? date;
  const UpcomingEntry({
    required this.show,
    required this.title,
    required this.season,
    this.poster,
    this.backdrop,
    this.episodes = const [],
    this.date,
  });

  /// "S2 E5 · The Name", "S5 E1–E8 · 8 episodes", or "Season 3".
  String get episodeLabel {
    if (episodes.isEmpty) return 'Season $season';
    final first = episodes.first;
    if (episodes.length > 1) {
      return 'S$season E${first.episode}–E${episodes.last.episode}'
          ' · ${episodes.length} episodes';
    }
    final name = first.name?.trim() ?? '';
    // TMDB fills unannounced names with "Episode 5", which only repeats E5.
    final placeholder =
        name.isEmpty || RegExp(r'^Episode \d+$').hasMatch(name);
    final code = 'S$season E${first.episode}';
    return placeholder ? code : '$code · $name';
  }

  /// The show as the rest of the app opens it. Watched marks, resume points
  /// and the My List star all hang off the title's key, so TMDB's nicer
  /// spelling is only used when it leads back to the same show.
  StreamItem toItem(int playlistId) => StreamItem(
        playlistId: playlistId,
        kind: StreamKind.series,
        name: showProgressKey(title) == show.key ? title : show.title,
        logo: backdrop ?? poster,
        url: '',
      );
}

/// Join shows with their schedules into date order. Anything already past is
/// dropped here, at read time, so a snapshot taken last week still reads
/// correctly today — even offline.
List<UpcomingEntry> buildUpcoming(List<TrackedShow> tracked,
    Map<String, ShowSchedule> schedules, DateTime today) {
  final out = <UpcomingEntry>[];
  for (final show in tracked) {
    final s = schedules[show.key];
    if (s == null) continue;
    final byDrop = <(int, DateTime), List<ScheduledEpisode>>{};
    for (final e in s.episodes) {
      if (daysUntil(e.date, today) < 0) continue;
      (byDrop[(e.season, e.date)] ??= []).add(e);
    }
    UpcomingEntry entry(int season, DateTime? date,
            [List<ScheduledEpisode> eps = const []]) =>
        UpcomingEntry(
          show: show,
          title: s.title,
          poster: s.poster,
          backdrop: s.backdrop,
          season: season,
          episodes: eps,
          date: date,
        );
    byDrop.forEach((k, eps) => out.add(entry(k.$1, k.$2,
        eps..sort((a, b) => a.episode.compareTo(b.episode)))));
    if (s.undatedSeason != null) out.add(entry(s.undatedSeason!, null));
  }
  out.sort((a, b) {
    if (a.date == null || b.date == null) {
      if (a.date != null) return -1;
      if (b.date != null) return 1;
    } else {
      final d = a.date!.compareTo(b.date!);
      if (d != 0) return d;
    }
    if (a.show.favorite != b.show.favorite) return a.show.favorite ? -1 : 1;
    return a.title.toLowerCase().compareTo(b.title.toLowerCase());
  });
  return out;
}

/// The next thing from each show — one card per show, for a rail.
List<UpcomingEntry> nextPerShow(List<UpcomingEntry> entries) {
  final seen = <String>{};
  return [
    for (final e in entries)
      if (e.date != null && seen.add(e.show.key)) e,
  ];
}

/// How far ahead the Home reminder looks. Beyond a fortnight it stops being a
/// reminder and starts being the Upcoming page.
const kReminderWindowDays = 14;

List<UpcomingEntry> favoritesComingSoon(
        List<UpcomingEntry> entries, DateTime today) =>
    [
      for (final e in nextPerShow(entries))
        if (e.show.favorite && daysUntil(e.date!, today) <= kReminderWindowDays)
          e,
    ];

// ---------------------------------------------------------------------------
// Refresh
// ---------------------------------------------------------------------------

/// Reads one show's schedule. Null means "couldn't find out", which is never
/// the same thing as "nothing is coming".
typedef ScheduleFetcher = Future<ShowSchedule?> Function(TrackedShow show);

/// Ask TMDB what is coming for [show]. The show's own record names only the
/// single next episode, so when there is one its season is read too — that is
/// where the rest of the announced dates are.
Future<ShowSchedule?> fetchSchedule(
    TmdbService svc, TrackedShow show, DateTime now) async {
  final air = await svc.airStatus(show.title);
  if (air == null) return null;
  final next = air.next;
  final season = next == null
      ? const <TmdbEpisode>[]
      : await svc.seasonEpisodesById(air.tmdbId, next.season,
          maxAge: const Duration(hours: 12));
  return scheduleFrom(air, season, now, fallbackTitle: show.title);
}

/// [season] is the full listing of `air.next`'s season, empty when there is
/// no next episode or the listing couldn't be read.
ShowSchedule scheduleFrom(
    ShowAirStatus air, List<TmdbEpisode> season, DateTime now,
    {String fallbackTitle = ''}) {
  final found = <(int, int), ScheduledEpisode>{};
  void add(int s, int e, String? airDate, String? name) {
    final date = parseAirDate(airDate);
    if (s < 1 || date == null || daysUntil(date, now) < 0) return;
    found[(s, e)] =
        ScheduledEpisode(season: s, episode: e, date: date, name: name);
  }

  final next = air.next, last = air.last;
  // `last` too: on the day itself TMDB already counts the episode as aired.
  for (final e in [last, next]) {
    if (e != null) add(e.season, e.episode, e.airDate, e.name);
  }
  if (next != null) {
    for (final e in season) {
      add(next.season, e.number, e.airDate, e.name);
    }
  }

  // Seasons beyond the one in progress. A season's air date is its premiere's.
  int? undated;
  if (!air.ended) {
    final current = [last?.season ?? 0, next?.season ?? 0]
        .reduce((a, b) => a > b ? a : b);
    for (final s in air.seasons) {
      final n = (s['season_number'] as num?)?.toInt() ?? 0;
      if (n <= current) continue;
      final date = s['air_date'] as String?;
      if (parseAirDate(date) != null) {
        add(n, 1, date, null);
      } else if (undated == null || n < undated) {
        undated = n;
      }
    }
  }

  return ShowSchedule(
    title: air.title.isEmpty ? fallbackTitle : air.title,
    poster: air.poster,
    backdrop: air.backdrop,
    ended: air.ended,
    episodes: found.values.toList(),
    undatedSeason: undated,
    checkedAt: now.millisecondsSinceEpoch,
  );
}

/// Overridable so tests drive the refresh without a network.
final scheduleFetcherProvider = FutureProvider<ScheduleFetcher>((ref) async {
  final svc = await ref.watch(tmdbServiceProvider.future);
  final clock = ref.watch(upcomingClockProvider);
  return (show) => fetchSchedule(svc, show, clock());
});

/// Overridable clock.
final upcomingClockProvider =
    Provider<DateTime Function()>((ref) => DateTime.now);

final upcomingProvider =
    AsyncNotifierProvider<UpcomingNotifier, List<UpcomingEntry>>(
        UpcomingNotifier.new);

class UpcomingNotifier extends AsyncNotifier<List<UpcomingEntry>> {
  /// Requests in flight at once. Low on purpose: this is background work that
  /// must never crowd out artwork or a stream lookup.
  static const _parallel = 3;

  /// How long a show that couldn't be read is left alone.
  static const _retryAfter = Duration(minutes: 15);

  /// Let the page that subscribed finish painting first.
  static const _startDelay = Duration(seconds: 2);

  Map<String, ShowSchedule>? _schedules;
  final _failedAt = <String, int>{};
  List<TrackedShow> _tracked = const [];
  bool _running = false;
  bool _disposed = false;

  DateTime _now() => ref.read(upcomingClockProvider)();

  @override
  Future<List<UpcomingEntry>> build() async {
    final timers = <Timer>[];
    _disposed = false;
    ref.onDispose(() {
      _disposed = true;
      for (final t in timers) {
        t.cancel();
      }
    });
    final online = ref.watch(isOnlineProvider);
    final repo = await ref.watch(repositoryProvider.future);
    final tracked = await ref.watch(trackedShowsProvider.future);
    _schedules ??= decodeSchedules(await repo.getSetting(kUpcomingCacheKey));
    _tracked = tracked;
    if (!_disposed) {
      if (online) timers.add(Timer(_startDelay, () => unawaited(_refresh())));
      // A TV can sit on this app for days: roll "tomorrow" over to "today"
      // and pick up whatever has come due, without waiting for a relaunch.
      timers.add(Timer.periodic(const Duration(hours: 1), (_) {
        _emit();
        if (online) unawaited(_refresh());
      }));
    }
    return buildUpcoming(tracked, _schedules!, _now());
  }

  void _emit() {
    if (_disposed) return;
    state = AsyncData(buildUpcoming(_tracked, _schedules!, _now()));
  }

  Future<void> _persist() async {
    final repo = await ref.read(repositoryProvider.future);
    await repo.setSetting(kUpcomingCacheKey, encodeSchedules(_schedules!));
  }

  bool _isDue(TrackedShow s) {
    final nowMs = _now().millisecondsSinceEpoch;
    final failed = _failedAt[s.key];
    if (failed != null && nowMs - failed < _retryAfter.inMilliseconds) {
      return false;
    }
    return _schedules![s.key]?.isDue(nowMs) ?? true;
  }

  /// Bring every due show up to date. One runner at a time; it re-reads the
  /// tracked list as it goes, so a show favorited mid-run is picked up by the
  /// same pass rather than starting a second one.
  Future<void> _refresh() async {
    if (_running || _disposed) return;
    _running = true;
    var landed = 0;
    final claimed = <String>{};
    try {
      final fetch = await ref.read(scheduleFetcherProvider.future);
      TrackedShow? next() {
        for (final s in _tracked) {
          if (!claimed.contains(s.key) && _isDue(s)) {
            claimed.add(s.key);
            return s;
          }
        }
        return null;
      }

      Future<void> worker() async {
        while (true) {
          final show = next();
          if (show == null) return;
          ShowSchedule? got;
          try {
            got = await fetch(show);
          } catch (_) {/* treated as "couldn't find out" */}
          if (got == null) {
            _failedAt[show.key] = _now().millisecondsSinceEpoch;
            continue;
          }
          _failedAt.remove(show.key);
          _schedules![show.key] = got;
          // Paint as it fills, but in batches: each emit re-sorts the list and
          // each persist rewrites the blob.
          if (++landed % 12 == 0) {
            _emit();
            await _persist();
          }
        }
      }

      await Future.wait([for (var i = 0; i < _parallel; i++) worker()]);
      if (landed > 0) {
        _emit();
        await _persist();
      }
    } catch (_) {
      // Database or container gone — the next build starts over.
    } finally {
      _running = false;
    }
  }
}

/// The Home reminder: My List shows with something landing in the next two
/// weeks.
final favoritesComingSoonProvider = Provider<List<UpcomingEntry>>((ref) {
  final all = ref.watch(upcomingProvider).valueOrNull ?? const [];
  return favoritesComingSoon(all, ref.watch(upcomingClockProvider)());
});
