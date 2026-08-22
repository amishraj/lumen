import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/models.dart';
import '../../state/downloads.dart';
import '../aurora_playback.dart';
import '../aurora_theme.dart';
import '../widgets/aurora_buttons.dart';
import '../aurora_navigation.dart';
import '../player/aurora_player.dart';
import '../player/mini_player.dart';

/// Downloads: everything on this device, what it costs in storage, and the
/// controls to manage it. The flight screen — it must be fully usable with no
/// network at all.
class AuroraDownloadsScreen extends ConsumerWidget {
  const AuroraDownloadsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tasks = ref.watch(downloadManagerProvider);
    final used = tasks.fold<int>(0, (sum, t) => sum + t.receivedBytes);
    final done = tasks.where((t) => t.status == DownloadStatus.done).length;

    return Scaffold(
      backgroundColor: Aurora.bg,
      appBar:
          AppBar(backgroundColor: Aurora.bg, title: const Text('Downloads')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: tasks.isEmpty
                ? const _Empty()
                : ListView(
                    padding: const EdgeInsets.fromLTRB(20, 8, 20, 40),
                    children: [
                      _StorageCard(
                          used: used, items: tasks.length, ready: done),
                      const SizedBox(height: 10),
                      for (final t in tasks) _TaskRow(task: t),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}

/// The storage feedback the feature was asked to give: how much of the device
/// these files occupy, stated plainly, with the ready-to-watch count.
class _StorageCard extends StatelessWidget {
  const _StorageCard(
      {required this.used, required this.items, required this.ready});
  final int used;
  final int items;
  final int ready;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Aurora.bgRaised,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Aurora.hairline),
      ),
      child: Row(children: [
        const Icon(Icons.sd_storage_rounded, color: Aurora.accent, size: 26),
        const SizedBox(width: 14),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('${formatBytes(used)} on this device',
                style: const TextStyle(
                    fontWeight: FontWeight.w800, fontSize: 16)),
            const SizedBox(height: 3),
            Text(
                '$items ${items == 1 ? 'title' : 'titles'} · '
                '$ready ready to watch offline',
                style: const TextStyle(color: Aurora.textDim, fontSize: 12.5)),
          ]),
        ),
      ]),
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.all(32),
      child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        Icon(Icons.download_rounded, size: 44, color: Aurora.textFaint),
        SizedBox(height: 14),
        Text('Nothing downloaded yet',
            style: TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
        SizedBox(height: 8),
        Text(
          'Use the Download button on any movie or episode.\n'
          'Downloads play without any connection — perfect for a flight.',
          textAlign: TextAlign.center,
          style: TextStyle(color: Aurora.textDim, height: 1.5),
        ),
      ]),
    );
  }
}

class _TaskRow extends ConsumerWidget {
  const _TaskRow({required this.task});
  final DownloadTask task;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mgr = ref.read(downloadManagerProvider.notifier);
    final t = task;

    final subtitle = switch (t.status) {
      DownloadStatus.done =>
        '${formatBytes(t.receivedBytes)}${t.quality != null ? ' · ${t.quality}' : ''} · tap to play',
      DownloadStatus.active => t.totalBytes != null
          ? '${formatBytes(t.receivedBytes)} of ${formatBytes(t.totalBytes!)}'
          : 'Downloading — ${formatBytes(t.receivedBytes)}',
      DownloadStatus.queued => 'Waiting…',
      DownloadStatus.paused =>
        'Paused · ${formatBytes(t.receivedBytes)} so far',
      DownloadStatus.error => t.error ?? 'Failed',
    };

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 5),
      decoration: BoxDecoration(
        color: Aurora.glass,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Aurora.hairline),
      ),
      child: Column(children: [
        AuroraListRow(
          icon: switch (t.status) {
            DownloadStatus.done => Icons.play_circle_fill_rounded,
            DownloadStatus.error => Icons.error_outline_rounded,
            DownloadStatus.paused => Icons.pause_circle_outline_rounded,
            _ => Icons.downloading_rounded,
          },
          iconColor: switch (t.status) {
            DownloadStatus.done => Aurora.good,
            DownloadStatus.error => const Color(0xFFFF6B6B),
            _ => Aurora.accent,
          },
          title: t.isEpisode ? '${t.showTitle} — ${t.title}' : t.title,
          subtitle: subtitle,
          onTap: () => _primaryAction(context, ref, mgr, t),
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            if (t.status == DownloadStatus.active ||
                t.status == DownloadStatus.queued)
              TextButton(
                  onPressed: () => mgr.pause(t.key),
                  child: const Text('Pause')),
            if (t.status == DownloadStatus.paused)
              TextButton(
                  onPressed: () => mgr.resume(t.key),
                  child: const Text('Resume')),
            if (t.status == DownloadStatus.error)
              TextButton(
                  onPressed: () => retryDownload(ref, t),
                  child: const Text('Retry')),
            TextButton(
              onPressed: () => _confirmDelete(context, mgr, t),
              child: const Text('Delete',
                  style: TextStyle(color: Color(0xFFFF6B6B))),
            ),
          ]),
        ),
        if (t.status == DownloadStatus.active ||
            t.status == DownloadStatus.paused)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: LinearProgressIndicator(
                value: t.fraction,
                minHeight: 4,
                backgroundColor: const Color(0x22FFFFFF),
                color: Aurora.accent,
              ),
            ),
          ),
      ]),
    );
  }

  /// Tap on the row: play when finished, otherwise the obvious state toggle.
  void _primaryAction(BuildContext context, WidgetRef ref,
      DownloadManager mgr, DownloadTask t) {
    switch (t.status) {
      case DownloadStatus.done:
        _play(context, ref, t);
      case DownloadStatus.paused:
        mgr.resume(t.key);
      case DownloadStatus.error:
        retryDownload(ref, t);
      case DownloadStatus.active:
      case DownloadStatus.queued:
        mgr.pause(t.key);
    }
  }

  void _play(BuildContext context, WidgetRef ref, DownloadTask t) {
    // Both shapes route through the player's normal resolve, which prefers
    // the finished download by key — so progress, scrobbling and watched
    // marks work identically on- and offline.
    if (t.isEpisode) {
      final item = StreamItem(
        playlistId: 0,
        kind: StreamKind.series,
        name: t.title,
        url: '',
      );
      pushFromTab(
          ref,
          pushAuroraPlayer(
            context,
            ref,
            (k) => AuroraPlayerScreen(
              key: k,
              item: item,
              queue: [item],
              playContext: AuroraPlayContext(
                title: t.showTitle ?? t.title,
                isShow: true,
                episodes: [(t.season ?? 1, t.episode ?? 1)],
              ),
            ),
          ));
    } else {
      unawaitedPlayMovie(context, ref, t.title);
    }
  }

  Future<void> _confirmDelete(
      BuildContext context, DownloadManager mgr, DownloadTask t) async {
    final ok = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            backgroundColor: Aurora.bgRaised,
            title: Text('Delete "${t.title}"?'),
            content: Text(
                'Frees ${formatBytes(t.receivedBytes)}. The title stays in the '
                'app — only the offline copy is removed.',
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
    if (ok) await mgr.delete(t.key);
  }
}

/// Fire-and-forget movie play from a downloads row (the resolver finds the
/// local file by key and never touches the network).
void unawaitedPlayMovie(BuildContext context, WidgetRef ref, String title) {
  AuroraPlayback.play(
    context,
    ref,
    StreamItem(playlistId: 0, kind: StreamKind.movie, name: title, url: ''),
  );
}
