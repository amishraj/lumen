import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/models.dart';
import '../../state/connectivity.dart';
import '../../state/downloads.dart';
import '../aurora_theme.dart';
import '../widgets/aurora_badges.dart';
import '../widgets/aurora_buttons.dart';
import '../widgets/aurora_image.dart';
import '../player/aurora_player.dart';

/// The offline library.
///
/// Everything on this screen comes from the local `downloads` table and files
/// saved beside the videos — no provider on this page can touch the network,
/// because the screen exists for the moments when there isn't one. That rules
/// out the usual poster pipeline (a remote URL through the shared cache) and
/// is why each download keeps its own artwork; see [AuroraOfflineImage].
///
/// Shape follows how people look for a downloaded thing: what's still coming
/// in first (it's the only part that's time-sensitive), then Movies, then
/// Shows — one tile per show, opening to its episodes, rather than fifty loose
/// episode rows from three different series interleaved by download time.
class AuroraDownloadsScreen extends ConsumerWidget {
  const AuroraDownloadsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lib = ref.watch(downloadLibraryProvider);
    final online = ref.watch(isOnlineProvider);
    final compact = Aurora.isCompact(context);
    // Rows are read from SQLite one microtask after this screen opens; until
    // they land an empty list means "not loaded", not "nothing saved".
    final loaded = ref.watch(downloadsReadyProvider).valueOrNull ?? false;

    return Scaffold(
      backgroundColor: Aurora.bg,
      appBar: AppBar(
        backgroundColor: Aurora.bg,
        title: const Text('Downloads'),
        actions: [
          if (!lib.isEmpty)
            IconButton(
              tooltip: 'Free up space',
              icon: const Icon(Icons.delete_sweep_outlined),
              onPressed: () => _confirmDeleteAll(context, ref, lib),
            ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 900),
            child: (lib.isEmpty && !loaded)
                ? const Center(
                    child: SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(strokeWidth: 2)))
                : lib.isEmpty
                    ? _Empty(online: online)
                    : ListView(
                        padding: EdgeInsets.fromLTRB(
                            compact ? 16 : 20, 8, compact ? 16 : 20, 40),
                        children: [
                          _StorageCard(lib: lib, online: online),
                          if (lib.pending.isNotEmpty) ...[
                            const _SectionHeader('Downloading'),
                            for (final t in lib.pending) _PendingRow(task: t),
                          ],
                          if (lib.movies.isNotEmpty) ...[
                            _SectionHeader('Movies', count: lib.movies.length),
                            _Grid(
                              children: [
                                for (final m in lib.movies)
                                  _PosterTile(
                                    title: m.title,
                                    subtitle: _movieSub(m),
                                    posterPath: m.posterPath,
                                    posterUrl: m.posterUrl,
                                    onTap: () =>
                                        playDownloadedMovie(context, m),
                                    onMore: () =>
                                        _titleSheet(context, ref, task: m),
                                  ),
                              ],
                            ),
                          ],
                          if (lib.shows.isNotEmpty) ...[
                            _SectionHeader('TV Shows', count: lib.shows.length),
                            _Grid(
                              children: [
                                for (final s in lib.shows)
                                  _PosterTile(
                                    title: s.title,
                                    subtitle:
                                        '${s.readyCount} ${s.readyCount == 1 ? 'episode' : 'episodes'} · ${formatBytes(s.bytes)}',
                                    posterPath: DownloadPaths.art(s.poster),
                                    posterUrl: s.posterUrl,
                                    onTap: () => Navigator.of(context).push(
                                        MaterialPageRoute(
                                            builder: (_) =>
                                                AuroraDownloadedShowScreen(
                                                    showKey: s.key))),
                                    onMore: () => _showSheet(context, ref, s),
                                  ),
                              ],
                            ),
                          ],
                        ],
                      ),
          ),
        ),
      ),
    );
  }

  static String _movieSub(DownloadTask m) {
    final bits = <String>[
      if (m.year != null && m.year!.isNotEmpty) m.year!,
      formatBytes(m.receivedBytes),
    ];
    return bits.join(' · ');
  }

  Future<void> _confirmDeleteAll(
      BuildContext context, WidgetRef ref, DownloadLibrary lib) async {
    final freed = lib.usedBytes;
    final ok = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            backgroundColor: Aurora.bgRaised,
            title: const Text('Delete all downloads?'),
            content: Text(
                'Frees ${formatBytes(freed)}. Titles stay in the app — only '
                'the offline copies are removed.',
                style: const TextStyle(color: Aurora.textDim)),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: const Text('Cancel')),
              FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: const Text('Delete all')),
            ],
          ),
        ) ??
        false;
    if (!ok || !context.mounted) return;
    ref.read(downloadManagerProvider.notifier).deleteAll();
    AuroraOfflineImage.forgetCachedExistence();
    _toast(context, 'Deleted everything — freed ${formatBytes(freed)}');
  }
}

// ---------------------------------------------------------------------------
// One show's episodes
// ---------------------------------------------------------------------------

/// The episodes of one downloaded show, by season. Watches the library rather
/// than taking a snapshot, so deleting the last episode closes the screen
/// instead of leaving an empty shell behind.
class AuroraDownloadedShowScreen extends ConsumerWidget {
  const AuroraDownloadedShowScreen({super.key, required this.showKey});
  final String showKey;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lib = ref.watch(downloadLibraryProvider);
    DownloadedShow? show;
    for (final s in lib.shows) {
      if (s.key == showKey) show = s;
    }
    if (show == null) {
      // Every episode was just deleted — leave rather than show an empty page.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted) Navigator.of(context).maybePop();
      });
      return const Scaffold(backgroundColor: Aurora.bg, body: SizedBox());
    }

    final seasons = <int, List<DownloadTask>>{};
    for (final e in show.episodes) {
      seasons.putIfAbsent(e.season ?? 0, () => []).add(e);
    }
    final ordered = seasons.keys.toList()..sort();

    return Scaffold(
      backgroundColor: Aurora.bg,
      appBar: AppBar(
        backgroundColor: Aurora.bg,
        title: Text(show.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: 'Delete all episodes',
            icon: const Icon(Icons.delete_sweep_outlined),
            onPressed: () => _deleteShow(context, ref, show!),
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 40),
              children: [
                _ShowHeader(show: show),
                for (final s in ordered) ...[
                  _SectionHeader(s == 0 ? 'Episodes' : 'Season $s',
                      count: seasons[s]!.length),
                  for (final e in seasons[s]!)
                    _EpisodeRow(
                      task: e,
                      onPlay: () =>
                          playDownloadedEpisode(context, show!.episodes, e),
                      onDelete: () => _deleteOne(context, ref, e),
                    ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _deleteOne(BuildContext context, WidgetRef ref, DownloadTask t) {
    ref.read(downloadManagerProvider.notifier).delete(t.key);
    AuroraOfflineImage.forgetCachedExistence();
    _toast(context, 'Removed — freed ${formatBytes(t.receivedBytes)}');
  }

  Future<void> _deleteShow(
      BuildContext context, WidgetRef ref, DownloadedShow s) async {
    final ok = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            backgroundColor: Aurora.bgRaised,
            title: Text('Delete all of ${s.title}?'),
            content: Text(
                '${s.episodes.length} downloaded '
                '${s.episodes.length == 1 ? 'episode' : 'episodes'}, '
                '${formatBytes(s.bytes)}.',
                style: const TextStyle(color: Aurora.textDim)),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: const Text('Cancel')),
              FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: const Text('Delete')),
            ],
          ),
        ) ??
        false;
    if (!ok || !context.mounted) return;
    final mgr = ref.read(downloadManagerProvider.notifier);
    final freed = s.bytes;
    for (final e in s.episodes) {
      mgr.delete(e.key);
    }
    AuroraOfflineImage.forgetCachedExistence();
    _toast(context, 'Removed ${s.title} — freed ${formatBytes(freed)}');
  }
}

class _ShowHeader extends StatelessWidget {
  const _ShowHeader({required this.show});
  final DownloadedShow show;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 6),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        AuroraOfflineImage(
          filePath: DownloadPaths.art(show.poster),
          fallbackUrl: show.posterUrl,
          width: 78,
          height: 117,
          fallbackText: show.title,
        ),
        const SizedBox(width: 14),
        Expanded(
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const SizedBox(height: 6),
            Text(show.title,
                style:
                    const TextStyle(fontSize: 19, fontWeight: FontWeight.w800)),
            const SizedBox(height: 6),
            Text(show.seasonSummary,
                style: const TextStyle(color: Aurora.textDim, fontSize: 12.5)),
            const SizedBox(height: 8),
            Row(children: [
              const OfflineChip(label: 'Offline', dense: true),
              const SizedBox(width: 8),
              Text(formatBytes(show.bytes),
                  style:
                      const TextStyle(color: Aurora.textFaint, fontSize: 11.5)),
            ]),
          ]),
        ),
      ]),
    );
  }
}

// ---------------------------------------------------------------------------
// Playback — always local, never a network resolve
// ---------------------------------------------------------------------------

/// Play a downloaded movie straight from disk.
///
/// Deliberately does NOT go through [AuroraPlayback.play]: that path is a
/// resolver (debrid memory, IMDb lookup, IPTV fallback) which happens to check
/// downloads first. From this screen the file is already known, and the one
/// thing that must never happen here is a network round trip.
void playDownloadedMovie(BuildContext context, DownloadTask t) {
  final path = t.path;
  if (path == null) return;
  Navigator.of(context).push(MaterialPageRoute(
    builder: (_) => AuroraPlayerScreen(
      item: StreamItem(
          playlistId: 0,
          kind: StreamKind.movie,
          name: t.title,
          url: path,
          logo: t.posterUrl),
      playContext: AuroraPlayContext(title: t.title),
    ),
  ));
}

/// Play one downloaded episode, queueing the show's other downloaded episodes
/// after it so an offline binge auto-advances. Only downloaded episodes go in
/// the queue — a gap would make the player try to resolve a stream mid-flight.
void playDownloadedEpisode(
    BuildContext context, List<DownloadTask> siblings, DownloadTask t) {
  final playable = [
    for (final e in siblings)
      if (e.isReady && e.path != null) e
  ];
  final index = playable.indexWhere((e) => e.key == t.key);
  if (index < 0) return;
  final queue = [
    for (final e in playable)
      StreamItem(
          playlistId: 0,
          kind: StreamKind.series,
          name: e.title,
          url: e.path!,
          logo: e.posterUrl)
  ];
  Navigator.of(context).push(MaterialPageRoute(
    builder: (_) => AuroraPlayerScreen(
      item: queue[index],
      queue: queue,
      startIndex: index,
      playContext: AuroraPlayContext(
        title: t.showTitle ?? t.title,
        isShow: true,
        episodes: [for (final e in playable) (e.season ?? 1, e.episode ?? 1)],
        overviews: [for (final e in playable) e.overview],
      ),
    ),
  ));
}

// ---------------------------------------------------------------------------
// Pieces
// ---------------------------------------------------------------------------

class _SectionHeader extends StatelessWidget {
  const _SectionHeader(this.title, {this.count});
  final String title;
  final int? count;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 22, 2, 10),
      child: Row(children: [
        Text(title,
            style: const TextStyle(
                fontSize: 16.5,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.2)),
        if (count != null) ...[
          const SizedBox(width: 8),
          Text('$count',
              style: const TextStyle(
                  color: Aurora.textFaint,
                  fontSize: 13,
                  fontWeight: FontWeight.w700)),
        ],
      ]),
    );
  }
}

/// Storage feedback, plus the offline state stated plainly — on a plane this
/// is the line that tells you the app is working as intended rather than
/// broken.
class _StorageCard extends StatelessWidget {
  const _StorageCard({required this.lib, required this.online});
  final DownloadLibrary lib;
  final bool online;

  @override
  Widget build(BuildContext context) {
    final ready = lib.readyCount;
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Aurora.bgRaised,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Aurora.hairline),
      ),
      child: Row(children: [
        Icon(online ? Icons.sd_storage_rounded : Icons.wifi_off_rounded,
            color: online ? Aurora.accent : Aurora.good, size: 26),
        const SizedBox(width: 14),
        Expanded(
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('${formatBytes(lib.usedBytes)} on this device',
                style:
                    const TextStyle(fontWeight: FontWeight.w800, fontSize: 16)),
            const SizedBox(height: 3),
            Text(
                online
                    ? '$ready ${ready == 1 ? 'title' : 'titles'} ready to watch offline'
                    : "You're offline — $ready ${ready == 1 ? 'title' : 'titles'} ready to watch",
                style: const TextStyle(color: Aurora.textDim, fontSize: 12.5)),
          ]),
        ),
      ]),
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty({required this.online});
  final bool online;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(32),
      child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        Icon(online ? Icons.download_rounded : Icons.wifi_off_rounded,
            size: 44, color: Aurora.textFaint),
        const SizedBox(height: 14),
        const Text('Nothing downloaded yet',
            style: TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
        const SizedBox(height: 8),
        Text(
          online
              ? 'Use the Download button on any movie or episode.\n'
                  'Downloads play without any connection — perfect for a flight.'
              : "You're offline and nothing is saved on this device yet.\n"
                  'Downloads have to be started while you have a connection.',
          textAlign: TextAlign.center,
          style: const TextStyle(color: Aurora.textDim, height: 1.5),
        ),
      ]),
    );
  }
}

/// Responsive poster grid — as many 2:3 tiles as fit, never fewer than two.
class _Grid extends StatelessWidget {
  const _Grid({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, c) {
      const spacing = 12.0;
      final target = Aurora.isCompact(context) ? 116.0 : 140.0;
      final columns = (c.maxWidth / (target + spacing)).floor().clamp(2, 6);
      final width = (c.maxWidth - spacing * (columns - 1)) / columns;
      return Wrap(
        spacing: spacing,
        runSpacing: 18,
        children: [
          for (final child in children) SizedBox(width: width, child: child),
        ],
      );
    });
  }
}

/// A poster tile in the offline grid. Tap plays (or opens the show); the
/// overflow dot is a full-size touch target for delete, because a long-press
/// is not a discoverable way to free up 4 GB.
class _PosterTile extends StatelessWidget {
  const _PosterTile({
    required this.title,
    required this.subtitle,
    required this.posterPath,
    required this.posterUrl,
    required this.onTap,
    required this.onMore,
  });

  final String title;
  final String subtitle;
  final String? posterPath;
  final String? posterUrl;
  final VoidCallback onTap;
  final VoidCallback onMore;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, c) {
      final w = c.maxWidth;
      final h = w * 1.5;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Stack(children: [
            GestureDetector(
              onTap: onTap,
              onLongPress: onMore,
              child: AuroraOfflineImage(
                filePath: posterPath,
                fallbackUrl: posterUrl,
                width: w,
                height: h,
                fallbackText: title,
              ),
            ),
            const DownloadedBadge(),
            Positioned(
              top: 0,
              right: 0,
              child: Semantics(
                label: 'More options for $title',
                button: true,
                child: InkWell(
                  onTap: onMore,
                  customBorder: const CircleBorder(),
                  child: const Padding(
                    padding: EdgeInsets.all(8),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                          color: Color(0xB3000000), shape: BoxShape.circle),
                      child: Padding(
                        padding: EdgeInsets.all(3),
                        child: Icon(Icons.more_horiz_rounded,
                            size: 17, color: Colors.white),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ]),
          const SizedBox(height: 7),
          Text(title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style:
                  const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
          const SizedBox(height: 2),
          Text(subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11, color: Aurora.textFaint)),
        ],
      );
    });
  }
}

/// One episode inside a show. Swipe to delete on a phone, and a delete button
/// for everything with a pointer or a remote.
class _EpisodeRow extends StatelessWidget {
  const _EpisodeRow(
      {required this.task, required this.onPlay, required this.onDelete});
  final DownloadTask task;
  final VoidCallback onPlay;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final label = task.episodeTitle?.trim().isNotEmpty == true
        ? task.episodeTitle!
        : task.title;
    return Dismissible(
      key: ValueKey('dl-${task.key}'),
      direction: DismissDirection.endToStart,
      background: Container(
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 22),
        margin: const EdgeInsets.symmetric(vertical: 4),
        decoration: BoxDecoration(
          color: const Color(0x33FF6B6B),
          borderRadius: BorderRadius.circular(14),
        ),
        child:
            const Icon(Icons.delete_outline_rounded, color: Color(0xFFFF6B6B)),
      ),
      onDismissed: (_) => onDelete(),
      child: AuroraListRow(
        icon: Icons.play_circle_fill_rounded,
        iconColor: Aurora.good,
        title: 'E${task.episode ?? 0} · $label',
        subtitle:
            '${formatBytes(task.receivedBytes)}${task.quality != null ? ' · ${task.quality}' : ''}',
        onTap: onPlay,
        trailing: IconButton(
          tooltip: 'Delete download',
          icon: const Icon(Icons.delete_outline_rounded,
              size: 20, color: Color(0xFFFF6B6B)),
          onPressed: onDelete,
        ),
      ),
    );
  }
}

/// An unfinished transfer: progress, and the one control that makes sense
/// next. Distinct from the finished grid on purpose — these are the rows the
/// user is waiting on, so they sit at the top and read as a queue.
class _PendingRow extends ConsumerWidget {
  const _PendingRow({required this.task});
  final DownloadTask task;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mgr = ref.read(downloadManagerProvider.notifier);
    final t = task;
    final subtitle = switch (t.status) {
      DownloadStatus.active => t.totalBytes != null
          ? '${formatBytes(t.receivedBytes)} of ${formatBytes(t.totalBytes!)}'
          : 'Downloading — ${formatBytes(t.receivedBytes)}',
      DownloadStatus.queued => 'Waiting…',
      DownloadStatus.paused =>
        'Paused · ${formatBytes(t.receivedBytes)} so far',
      DownloadStatus.error => t.error ?? 'Failed',
      DownloadStatus.done => formatBytes(t.receivedBytes),
    };

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      decoration: BoxDecoration(
        color: Aurora.glass,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Aurora.hairline),
      ),
      child: Column(children: [
        AuroraListRow(
          icon: switch (t.status) {
            DownloadStatus.error => Icons.error_outline_rounded,
            DownloadStatus.paused => Icons.pause_circle_outline_rounded,
            _ => Icons.downloading_rounded,
          },
          iconColor: t.status == DownloadStatus.error
              ? const Color(0xFFFF6B6B)
              : Aurora.accent,
          title: t.isEpisode ? '${t.showTitle} — ${t.title}' : t.title,
          subtitle: subtitle,
          onTap: () => _primary(context, ref, mgr, t),
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            IconButton(
              tooltip: switch (t.status) {
                DownloadStatus.paused => 'Resume',
                DownloadStatus.error => 'Retry',
                _ => 'Pause',
              },
              icon: Icon(
                  switch (t.status) {
                    DownloadStatus.paused => Icons.play_arrow_rounded,
                    DownloadStatus.error => Icons.refresh_rounded,
                    _ => Icons.pause_rounded,
                  },
                  size: 20,
                  color: Aurora.text),
              onPressed: () => _primary(context, ref, mgr, t),
            ),
            IconButton(
              tooltip: 'Cancel download',
              icon: const Icon(Icons.close_rounded,
                  size: 20, color: Color(0xFFFF6B6B)),
              onPressed: () {
                mgr.delete(t.key);
                _toast(context, 'Cancelled "${t.title}"');
              },
            ),
          ]),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: t.status == DownloadStatus.error ? 0 : t.fraction,
              minHeight: 4,
              backgroundColor: const Color(0x22FFFFFF),
              color: t.status == DownloadStatus.error
                  ? const Color(0xFFFF6B6B)
                  : Aurora.accent,
            ),
          ),
        ),
      ]),
    );
  }

  void _primary(BuildContext context, WidgetRef ref, DownloadManager mgr,
      DownloadTask t) {
    switch (t.status) {
      case DownloadStatus.paused:
        mgr.resume(t.key);
      case DownloadStatus.error:
        retryDownload(ref, t);
      case DownloadStatus.active:
      case DownloadStatus.queued:
        mgr.pause(t.key);
      case DownloadStatus.done:
        break;
    }
  }
}

// ---------------------------------------------------------------------------
// Sheets & toasts
// ---------------------------------------------------------------------------

/// Per-title actions. A sheet rather than a dialog: delete is the reason the
/// user opened it, so it should be one thumb-reach away and it should happen
/// the instant it's tapped — the file is always re-downloadable, which is what
/// makes a confirmation step pure friction here.
Future<void> _titleSheet(BuildContext context, WidgetRef ref,
    {required DownloadTask task}) async {
  await _sheet(context, title: task.title, items: [
    _SheetItem(
      icon: Icons.play_arrow_rounded,
      label: 'Play',
      onTap: () => playDownloadedMovie(context, task),
    ),
    _SheetItem(
      icon: Icons.delete_outline_rounded,
      label: 'Delete download · ${formatBytes(task.receivedBytes)}',
      destructive: true,
      onTap: () {
        ref.read(downloadManagerProvider.notifier).delete(task.key);
        AuroraOfflineImage.forgetCachedExistence();
        _toast(context, 'Removed — freed ${formatBytes(task.receivedBytes)}');
      },
    ),
  ]);
}

Future<void> _showSheet(
    BuildContext context, WidgetRef ref, DownloadedShow show) async {
  await _sheet(context, title: show.title, items: [
    _SheetItem(
      icon: Icons.list_rounded,
      label: 'Episodes',
      onTap: () => Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => AuroraDownloadedShowScreen(showKey: show.key))),
    ),
    _SheetItem(
      icon: Icons.delete_outline_rounded,
      label: 'Delete all episodes · ${formatBytes(show.bytes)}',
      destructive: true,
      onTap: () {
        final mgr = ref.read(downloadManagerProvider.notifier);
        for (final e in show.episodes) {
          mgr.delete(e.key);
        }
        AuroraOfflineImage.forgetCachedExistence();
        _toast(context,
            'Removed ${show.title} — freed ${formatBytes(show.bytes)}');
      },
    ),
  ]);
}

class _SheetItem {
  const _SheetItem({
    required this.icon,
    required this.label,
    required this.onTap,
    this.destructive = false,
  });
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool destructive;
}

Future<void> _sheet(BuildContext context,
    {required String title, required List<_SheetItem> items}) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: Aurora.bgRaised,
    showDragHandle: true,
    shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
    builder: (sheetContext) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
          child: Text(title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style:
                  const TextStyle(fontWeight: FontWeight.w800, fontSize: 15.5)),
        ),
        for (final it in items)
          ListTile(
            leading: Icon(it.icon,
                color: it.destructive ? const Color(0xFFFF6B6B) : Aurora.text),
            title: Text(it.label,
                style: TextStyle(
                    color:
                        it.destructive ? const Color(0xFFFF6B6B) : Aurora.text,
                    fontWeight: FontWeight.w600,
                    fontSize: 14.5)),
            onTap: () {
              // Pop first so the action runs against a live tree — pushing the
              // player from under a closing sheet fights the pop animation.
              Navigator.of(sheetContext).pop();
              it.onTap();
            },
          ),
        const SizedBox(height: 6),
      ]),
    ),
  );
}

void _toast(BuildContext context, String message) {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context)
    ..clearSnackBars()
    ..showSnackBar(SnackBar(
      backgroundColor: Aurora.bgRaised,
      duration: const Duration(seconds: 2),
      content: Text(message, style: const TextStyle(color: Aurora.text)),
    ));
}
