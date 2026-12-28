import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/models.dart';
import '../../state/archive.dart';
import '../../state/providers.dart';
import '../aurora_focus.dart';
import '../aurora_navigation.dart';
import '../aurora_theme.dart';
import '../screens/aurora_archive.dart';
import '../screens/aurora_continue.dart';
import '../screens/aurora_upcoming.dart';
import '../widgets/aurora_cards.dart';
import '../widgets/aurora_shelf.dart';
import '../widgets/aurora_upcoming_card.dart';
import '../widgets/aurora_up_to_nav.dart';
import '../../state/connectivity.dart';
import '../../state/downloads.dart';
import '../../state/upcoming.dart';
import '../screens/aurora_downloads.dart';
import '../widgets/aurora_buttons.dart';

/// Everything that's *yours*: in-progress, favorites by type, recent history.
class AuroraMyStuffPage extends ConsumerWidget {
  const AuroraMyStuffPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final margin = Aurora.margin(context);
    final posterW = Aurora.posterWidth(context);
    final wideW = Aurora.wideWidth(context);
    final liveW = wideW * 0.82;

    final cwSplit = ref.watch(continueWatchingSplitProvider).valueOrNull;
    final continueW = cwSplit?.own;
    final cwExternal = cwSplit?.external;
    final movies =
        ref.watch(favoritesByKindProvider(StreamKind.movie)).valueOrNull;
    final shows =
        ref.watch(favoritesByKindProvider(StreamKind.series)).valueOrNull;
    final channels =
        ref.watch(favoritesByKindProvider(StreamKind.live)).valueOrNull;
    final recent = ref.watch(recentlyWatchedProvider).valueOrNull;

    final archived = ref.watch(archivedItemsProvider).valueOrNull;
    final upcoming = ref.watch(upcomingProvider).valueOrNull;
    final upNext = upcoming == null ? null : nextPerShow(upcoming);
    final tracksShows =
        ref.watch(trackedShowsProvider).valueOrNull?.isNotEmpty ?? false;

    final empty = !tracksShows &&
        (continueW?.isEmpty ?? false) &&
        (cwExternal?.isEmpty ?? true) &&
        (movies?.isEmpty ?? false) &&
        (shows?.isEmpty ?? false) &&
        (channels?.isEmpty ?? false) &&
        (archived?.isEmpty ?? true) &&
        (recent?.isEmpty ?? false);

    return AuroraNavScrollView(
      builder: (scroll) => AuroraRowScope(
        // Row-aware Up/Down — a single column of horizontal shelves, like
        // Home. AuroraRowScope bounds the search to this page's own FocusScope
        // so it never leaks into the top nav bar's shared scope.
        child: CustomScrollView(controller: scroll, slivers: [
      SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.fromLTRB(margin, Aurora.topPad(context) + 12, margin, 0),
          child:
              Text('My Stuff', style: Aurora.display.copyWith(fontSize: 30)),
        ),
      ),
      if (empty)
        const SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
            child: Text(
              'Nothing saved yet.\nAdd titles to My List, or just start watching.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Aurora.textFaint, height: 1.6),
            ),
          ),
        )
      else
        SliverList(
          delegate: SliverChildListDelegate.fixed([
            if (downloadsSupported)
              Padding(
                padding: EdgeInsets.fromLTRB(margin, 18, margin, 0),
                child: _DownloadsEntry(),
              ),
            // With nothing dated there is no rail to hang a › on, so the page
            // gets a plain entry instead of disappearing.
            if (tracksShows && upNext != null && upNext.isEmpty)
              Padding(
                padding: EdgeInsets.fromLTRB(margin, 6, margin, 0),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: AuroraListRow(
                    icon: Icons.event_rounded,
                    title: 'Upcoming Episodes',
                    subtitle: 'No dates announced for your shows yet',
                    onTap: () => openUpcoming(context),
                  ),
                ),
              ),
            // Capped like Home's — the › header opens the full list.
            AuroraShelf<StreamItem>(
              title: 'Continue Watching',
              items: continueW?.take(kContinueWatchingRailLimit).toList(),
              totalCount: continueW?.length,
              onMore: (continueW != null && continueW.isNotEmpty)
                  ? () => openContinueWatching(context)
                  : null,
              rowHeight: wideW * 9 / 16 + 10,
              skeletonWidth: wideW,
              itemBuilder: (context, it, i) => AuroraWideCard(
                item: it,
                width: wideW,
                onTap: () => openAuroraItem(context, ref, it),
                onLongPress: () => dismissFromContinueWatching(ref, it),
              ),
            ),
            // Present only when Trakt attributes resume points to an outside
            // streaming service; otherwise it removes itself.
            AuroraShelf<StreamItem>(
              title: cwSplit?.externalLabel == null
                  ? 'Continue elsewhere'
                  : 'Continue on ${cwSplit!.externalLabel}',
              items: cwExternal?.take(kContinueWatchingRailLimit).toList(),
              totalCount: cwExternal?.length,
              hideWhileLoading: true,
              onMore: (cwExternal != null && cwExternal.isNotEmpty)
                  ? () => openContinueWatching(context)
                  : null,
              rowHeight: wideW * 9 / 16 + 10,
              skeletonWidth: wideW,
              itemBuilder: (context, it, i) => AuroraWideCard(
                item: it,
                width: wideW,
                onTap: () => openAuroraItem(context, ref, it),
                onLongPress: () => dismissFromContinueWatching(ref, it),
              ),
            ),
            AuroraShelf<UpcomingEntry>(
              title: 'Upcoming Episodes',
              items: upNext?.take(kContinueWatchingRailLimit).toList(),
              totalCount: upNext?.length,
              hideWhileLoading: true,
              onMore: () => openUpcoming(context),
              rowHeight: AuroraUpcomingCard.rowHeight(wideW),
              skeletonWidth: wideW,
              itemBuilder: (context, e, i) =>
                  AuroraUpcomingCard(entry: e, width: wideW),
            ),
            AuroraShelf<StreamItem>(
              title: 'My Movies',
              items: movies,
              rowHeight: posterW * 1.5 + 56,
              skeletonWidth: posterW,
              itemBuilder: (context, it, i) => AuroraPosterCard(
                item: it,
                width: posterW,
                onTap: () => openAuroraItem(context, ref, it),
              ),
            ),
            AuroraShelf<StreamItem>(
              title: 'My Shows',
              items: shows,
              rowHeight: posterW * 1.5 + 56,
              skeletonWidth: posterW,
              itemBuilder: (context, it, i) => AuroraPosterCard(
                item: it,
                width: posterW,
                onTap: () => openAuroraItem(context, ref, it),
              ),
            ),
            AuroraShelf<StreamItem>(
              title: 'My Channels',
              items: channels,
              rowHeight: liveW * 9 / 16 + 40,
              skeletonWidth: liveW,
              itemBuilder: (context, it, i) => AuroraLiveCard(
                item: it,
                width: liveW,
                onTap: () => openAuroraItem(context, ref, it,
                    liveQueue: channels),
              ),
            ),
            AuroraShelf<StreamItem>(
              title: 'Archive',
              items: archived?.take(kContinueWatchingRailLimit).toList(),
              totalCount: archived?.length,
              hideWhileLoading: true,
              onMore: (archived != null && archived.isNotEmpty)
                  ? () => openArchive(context)
                  : null,
              rowHeight: wideW * 9 / 16 + 10,
              skeletonWidth: wideW,
              itemBuilder: (context, it, i) => AuroraWideCard(
                item: it,
                width: wideW,
                onTap: () => openAuroraItem(context, ref, it),
              ),
            ),
            AuroraShelf<StreamItem>(
              title: 'Recently Watched',
              items: recent,
              rowHeight: wideW * 9 / 16 + 10,
              skeletonWidth: wideW,
              itemBuilder: (context, it, i) => AuroraWideCard(
                item: it,
                width: wideW,
                onTap: () => openAuroraItem(context, ref, it),
              ),
            ),
            SizedBox(height: Aurora.bottomPad(context)),
          ]),
        ),
    ]),
      ),
    );
  }
}


/// Compact gateway to the Downloads screen, with live storage feedback.
class _DownloadsEntry extends ConsumerWidget {
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lib = ref.watch(downloadLibraryProvider);
    final online = ref.watch(isOnlineProvider);
    final downloading = lib.pending
        .where((t) =>
            t.status == DownloadStatus.active ||
            t.status == DownloadStatus.queued)
        .length;

    // The subtitle says the most useful true thing for the moment: what's
    // still coming in while something is downloading, what plays right now
    // when there's no network, and the storage cost otherwise.
    final String subtitle;
    if (downloading > 0) {
      subtitle = '$downloading downloading · ${formatBytes(lib.usedBytes)}';
    } else if (!online && lib.hasReady) {
      subtitle =
          "Offline — ${lib.readyCount} ${lib.readyCount == 1 ? 'title' : 'titles'} ready to watch";
    } else if (lib.isEmpty) {
      subtitle = 'Save movies & episodes to watch offline';
    } else {
      final movies = lib.movies.length;
      final shows = lib.shows.length;
      final parts = [
        if (movies > 0) '$movies ${movies == 1 ? 'movie' : 'movies'}',
        if (shows > 0) '$shows ${shows == 1 ? 'show' : 'shows'}',
      ];
      subtitle =
          '${parts.isEmpty ? 'In progress' : parts.join(' · ')} · ${formatBytes(lib.usedBytes)}';
    }

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 560),
      child: AuroraListRow(
        icon: online ? Icons.download_rounded : Icons.wifi_off_rounded,
        iconColor: online ? Aurora.accent : Aurora.good,
        title: 'Downloads',
        subtitle: subtitle,
        onTap: () => Navigator.of(context).push(MaterialPageRoute(
            builder: (_) => const AuroraDownloadsScreen())),
      ),
    );
  }
}
