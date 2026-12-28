import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/models.dart';
import '../../state/archive.dart';
import '../../state/downloads.dart';
import '../../state/providers.dart';
import '../../state/title_art.dart';
import '../../shared/title_utils.dart';
import '../aurora_focus.dart';
import '../aurora_theme.dart';
import 'aurora_badges.dart';
import 'aurora_image.dart';

// ---------------------------------------------------------------------------
// Per-card state, subscribed one answer at a time
// ---------------------------------------------------------------------------
//
// A card needs three facts about its title: seen, how far in, and is there a
// copy on the device. All three live in whole-library providers that get
// invalidated together — by the account sync, by the Trakt refresh, by every
// return from the player. Read whole, that re-emission rebuilds every card on
// every mounted page; read through `select`, Riverpod compares the extracted
// value and rebuilds only the cards whose own answer moved.

bool _watched(WidgetRef ref, StreamItem item) {
  final id = item.id;
  if (id == null) {
    // No library row (debrid-only): the archive holds these by title.
    if (item.kind == StreamKind.live) return false;
    final key = favKeyForItem(item);
    return ref.watch(archiveProvider
        .select((v) => v.valueOrNull?.contains(key) ?? false));
  }
  return ref.watch(
      watchedIdsProvider.select((v) => v.valueOrNull?.contains(id) ?? false));
}

double? _fraction(WidgetRef ref, StreamItem item) {
  final id = item.id;
  if (id == null) return null;
  return ref.watch(progressFractionsProvider.select((v) => v.valueOrNull?[id]));
}

bool _downloaded(WidgetRef ref, StreamItem item) {
  if (item.kind == StreamKind.live) return false;
  return ref.watch(downloadedTitleKeysProvider.select((keys) =>
      hasOfflineCopy(keys, item.name, isShow: item.kind == StreamKind.series)));
}

/// 2:3 poster card — the default card for movies & shows. Title sits under
/// the art (IPTV libraries are full of missing/typographic posters, so a
/// naked grid would be unbrowsable). Watched/progress overlays included.
class AuroraPosterCard extends ConsumerWidget {
  const AuroraPosterCard({
    super.key,
    required this.item,
    required this.onTap,
    required this.width,
    this.autofocus = false,
    this.showSourceBadge = false,
  });

  final StreamItem item;
  final VoidCallback onTap;
  final double width;
  final bool autofocus;

  /// Mark where this entry plays from (search results): "IPTV" for library
  /// items; items without a library id play via debrid and stay unbadged.
  final bool showSourceBadge;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final h = width * 1.5;
    // Every one of these is read through `select`, and on a page of shelves
    // that is the difference between a smooth refresh and a visible one.
    // Watching the provider whole means the card rebuilds whenever the
    // provider re-emits AT ALL — and a sync, a Trakt pull or coming back from
    // the player invalidates all three at once, so every card on every
    // mounted page rebuilt (twice: loading, then data) for a set whose answer
    // for THIS title almost never changed. `select` narrows the subscription
    // to this card's own bool/double, so only the cards that actually changed
    // repaint. See [AuroraWideCard], which does the same.
    final watched = _watched(ref, item);
    final fraction = _fraction(ref, item);
    final parts = item.kind == StreamKind.live
        ? TitleParts(item.name, null)
        : cleanTitle(item.name);
    // "There's a copy of this on the device" — the minimal indicator that
    // makes the always-prefer-the-download rule visible instead of magic.
    final downloaded = _downloaded(ref, item);

    return AuroraFocusable(
      autofocus: autofocus,
      onActivate: onTap,
      radius: 12,
      scale: 1.07,
      builder: (context, focused) => SizedBox(
        width: width,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Stack(children: [
              AuroraImage(
                url: item.logo,
                width: width,
                height: h,
                radius: 12,
                fallbackText: parts.title,
              ),
              if (item.kind == StreamKind.live ||
                  (showSourceBadge && item.id != null))
                const Positioned(top: 8, left: 8, child: IptvBadge()),
              // Watched and in-progress are mutually exclusive: a finished item
              // shows the check (saveProgress marks watched at ≥90%, so its
              // stored fraction would otherwise also paint a ~90% stripe —
              // never both), an unfinished one shows the progress stripe.
              if (downloaded) const DownloadedBadge(),
              if (watched)
                const SeenBadge()
              else if (fraction != null)
                ClipRRect(
                  borderRadius:
                      const BorderRadius.vertical(bottom: Radius.circular(12)),
                  child: SizedBox(
                      width: width,
                      height: h,
                      child: Stack(children: [
                        ProgressStripe(fraction: fraction),
                      ])),
                ),
            ]),
            const SizedBox(height: 7),
            Text(
              parts.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: focused ? Aurora.text : Aurora.textDim,
              ),
            ),
            if (item.rating != null && item.rating! > 0) ...[
              const SizedBox(height: 3),
              ImdbChip(item.rating!),
            ],
          ],
        ),
      ),
    );
  }
}

/// 16:9 landscape card with the title set inside on a legibility gradient —
/// used for Continue Watching, trending and editorial rows. Shows a Resume
/// affordance when the item has partial progress and holds focus.
class AuroraWideCard extends ConsumerWidget {
  const AuroraWideCard({
    super.key,
    required this.item,
    required this.onTap,
    required this.width,
    this.autofocus = false,
    this.onLongPress,
  });

  final StreamItem item;
  final VoidCallback onTap;
  final double width;
  final bool autofocus;

  /// Optional press-and-hold action (Continue Watching uses it to clear the
  /// entry) — the native Android-TV "remove from row" gesture, with no extra
  /// on-card focus stop cluttering left/right navigation.
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final h = width * 9 / 16;
    final watched = _watched(ref, item);
    final fraction = _fraction(ref, item);
    final parts = cleanTitle(item.name);
    final downloaded = _downloaded(ref, item);
    // A finished item never offers "Resume" — watched wins over a stale
    // ≥90% resume point (see AuroraPosterCard).
    final resumable =
        !watched && fraction != null && fraction >= 0.02 && fraction <= 0.97;

    return AuroraFocusable(
      autofocus: autofocus,
      onActivate: onTap,
      onLongPress: onLongPress,
      radius: 12,
      scale: 1.06,
      builder: (context, focused) => SizedBox(
        width: width,
        height: h,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Stack(fit: StackFit.expand, children: [
            AuroraImage(
              url: item.logo,
              width: width,
              height: h,
              radius: 0,
              fallbackText: parts.title,
              onMissing: item.kind == StreamKind.live
                  ? null
                  : (_) => _TitleArt(item: item, width: width, height: h),
            ),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.bottomCenter,
                  end: Alignment.topCenter,
                  colors: [Color(0xCC05060A), Colors.transparent],
                  stops: [0.0, 0.62],
                ),
              ),
            ),
            Positioned(
              left: 11,
              right: 11,
              bottom: 9,
              child: Row(children: [
                // Inline rather than a corner badge: this card's corners are
                // already spoken for (live, watched) and its bottom-left is
                // the title line, so the marker rides with the title.
                if (downloaded) ...[
                  const Icon(Icons.download_done_rounded,
                      size: 13, color: Aurora.good),
                  const SizedBox(width: 5),
                ],
                Expanded(
                  child: Text(parts.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700)),
                ),
                if (item.rating != null && item.rating! > 0) ...[
                  const SizedBox(width: 8),
                  ImdbChip(item.rating!),
                ],
              ]),
            ),
            // Resume affordance while focused.
            if (resumable)
              AnimatedOpacity(
                duration: Aurora.fast,
                opacity: focused ? 1 : 0,
                child: Center(
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                    decoration: BoxDecoration(
                      color: const Color(0xD9FFFFFF),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      const Icon(Icons.play_arrow_rounded,
                          size: 17, color: Aurora.bg),
                      const SizedBox(width: 4),
                      Text('Resume · ${(fraction * 100).round()}%',
                          style: const TextStyle(
                              color: Aurora.bg,
                              fontSize: 12,
                              fontWeight: FontWeight.w800)),
                    ]),
                  ),
                ),
              ),
            if (item.kind == StreamKind.live)
              const Positioned(top: 8, left: 8, child: IptvBadge()),
            if (watched)
              const SeenBadge()
            else if (fraction != null)
              ProgressStripe(fraction: fraction),
          ]),
        ),
      ),
    );
  }
}

/// What a wide card draws when its item has no artwork of its own: a title
/// the IPTV library doesn't carry (debrid-only) or whose logo link is dead.
class _TitleArt extends ConsumerWidget {
  const _TitleArt(
      {required this.item, required this.width, required this.height});

  final StreamItem item;
  final double width;
  final double height;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // The raw name, exactly as the title page asks — so both read one cached
    // record and show one picture.
    final art = ref.watch(titleArtProvider(
        (title: item.name, isShow: item.kind == StreamKind.series)));
    return AuroraImage(
      url: art.valueOrNull,
      width: width,
      height: height,
      radius: 0,
      fallbackText: cleanTitle(item.name).title,
    );
  }
}

/// Live-channel card: contained logo on a dark tile, channel number + name
/// beneath. Never crops logos.
class AuroraLiveCard extends StatelessWidget {
  const AuroraLiveCard({
    super.key,
    required this.item,
    required this.onTap,
    required this.width,
    this.autofocus = false,
  });

  final StreamItem item;
  final VoidCallback onTap;
  final double width;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    final h = width * 9 / 16;
    return AuroraFocusable(
      autofocus: autofocus,
      onActivate: onTap,
      radius: 12,
      scale: 1.06,
      builder: (context, focused) => SizedBox(
        width: width,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Stack(children: [
              AuroraLogoTile(
                url: item.logo,
                width: width,
                height: h,
                radius: 12,
                fallbackText: item.name,
                borderColor: focused ? Colors.transparent : null,
              ),
              const Positioned(top: 7, left: 7, child: IptvBadge(small: true)),
            ]),
            const SizedBox(height: 7),
            Row(children: [
              if (item.num != null) ...[
                Text('${item.num}',
                    style: const TextStyle(
                        color: Aurora.accent,
                        fontSize: 11,
                        fontWeight: FontWeight.w800)),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: Text(item.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: focused ? Aurora.text : Aurora.textDim)),
              ),
            ]),
          ],
        ),
      ),
    );
  }
}
