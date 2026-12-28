import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../shared/smooth_scroll.dart';
import '../../state/upcoming.dart';
import '../aurora_focus.dart';
import '../aurora_theme.dart';
import '../widgets/aurora_buttons.dart';
import '../widgets/aurora_image.dart';
import '../widgets/aurora_upcoming_card.dart';

/// Every announced episode for the shows you follow, in the order they air.
///
/// "Follow" is anything watched, saved, or archived — an archived show coming
/// back is exactly the news worth surfacing, so those are labelled rather than
/// left out.
class AuroraUpcomingScreen extends ConsumerWidget {
  const AuroraUpcomingScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final margin = Aurora.margin(context);
    final async = ref.watch(upcomingProvider);
    final entries = async.valueOrNull;
    final today = ref.watch(upcomingClockProvider)();

    // Headings and entries flattened into one lazily built list. Entries
    // arrive in date order, so a heading goes in wherever the label changes.
    final lines = <Object>[];
    String? heading;
    for (final e in entries ?? const <UpcomingEntry>[]) {
      final label = airSectionLabel(e.date, today);
      if (label != heading) lines.add(heading = label);
      lines.add(e);
    }

    return Scaffold(
      backgroundColor: Aurora.bg,
      body: SmoothScrollArea(
        builder: (context, scroll) =>
            CustomScrollView(controller: scroll, slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                  margin, Aurora.topPad(context) - 20, margin, 6),
              child: SafeArea(
                bottom: false,
                child: Row(children: [
                  AuroraIconButton(
                    icon: Icons.arrow_back_rounded,
                    tooltip: 'Back',
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text('Upcoming Episodes',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Aurora.display.copyWith(
                            fontSize: Aurora.isCompact(context) ? 24 : 30)),
                  ),
                ]),
              ),
            ),
          ),
          if (entries == null && !async.hasError)
            const SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                  child: SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2))),
            )
          else if (lines.isEmpty)
            const SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: Text(
                  'Nothing announced yet.\n'
                  'New episodes of shows you watch or save will appear here.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Aurora.textFaint, height: 1.6),
                ),
              ),
            )
          else
            SliverPadding(
              padding: EdgeInsets.symmetric(horizontal: margin),
              sliver: SliverList.builder(
                itemCount: lines.length,
                itemBuilder: (context, i) => switch (lines[i]) {
                  final UpcomingEntry e =>
                    _UpcomingRow(entry: e, today: today, autofocus: i == 1),
                  final label => Padding(
                      padding: const EdgeInsets.only(top: 24, bottom: 8),
                      child: Text('$label', style: Aurora.shelfTitle),
                    ),
                },
              ),
            ),
          SliverToBoxAdapter(child: SizedBox(height: Aurora.bottomPad(context))),
        ]),
      ),
    );
  }
}

class _UpcomingRow extends ConsumerWidget {
  const _UpcomingRow(
      {required this.entry, required this.today, required this.autofocus});
  final UpcomingEntry entry;
  final DateTime today;
  final bool autofocus;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final artW = Aurora.isCompact(context) ? 104.0 : 148.0;
    final String? tag = entry.show.archived
        ? 'Archived'
        : entry.show.favorite
            ? 'My List'
            : null;
    return Align(
      alignment: Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 920),
        child: AuroraFocusable(
          autofocus: autofocus,
          onActivate: () => openUpcomingEntry(context, ref, entry),
          radius: 16,
          scale: 1.01,
          builder: (context, focused) => AnimatedContainer(
            duration: Aurora.fast,
            margin: const EdgeInsets.symmetric(vertical: 4),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: focused ? Aurora.glassHi : Aurora.glass,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: Aurora.hairline),
            ),
            child: Row(children: [
              AuroraImage(
                url: entry.backdrop ?? entry.poster,
                width: artW,
                height: artW * 9 / 16,
                radius: 9,
                fallbackText: entry.title,
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(entry.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontWeight: FontWeight.w700, fontSize: 14.5)),
                    const SizedBox(height: 3),
                    Text(entry.episodeLabel,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 12.5, color: Aurora.textDim)),
                    if (tag != null) ...[
                      const SizedBox(height: 3),
                      Text(tag, style: Aurora.caption),
                    ],
                  ],
                ),
              ),
              // The undated section's heading already says so.
              if (entry.date != null) ...[
                const SizedBox(width: 12),
                AirDayChip(date: entry.date, today: today),
              ],
            ]),
          ),
        ),
      ),
    );
  }
}

/// Opens the full Upcoming page.
void openUpcoming(BuildContext context) {
  Navigator.of(context).push(MaterialPageRoute(
    builder: (_) => const AuroraUpcomingScreen(),
  ));
}
