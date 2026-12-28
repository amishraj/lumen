import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/models.dart';
import '../../state/providers.dart';
import '../../state/upcoming.dart';
import '../aurora_focus.dart';
import '../aurora_navigation.dart';
import '../aurora_theme.dart';
import 'aurora_image.dart';

/// Open the show an upcoming episode belongs to — the library's own entry when
/// it carries one, otherwise by name, like Continue Watching.
void openUpcomingEntry(BuildContext context, WidgetRef ref, UpcomingEntry e) {
  final pl = ref.read(activePlaylistProvider);
  if (pl?.id == null) return;
  final item = e.toItem(pl!.id!);
  final hit = ref
      .read(titleIndexProvider)
      .valueOrNull
      ?.match(item.name, kind: StreamKind.series);
  openAuroraItem(context, ref, hit ?? item);
}

/// When it airs, as a chip. Today is the only one that shouts.
class AirDayChip extends StatelessWidget {
  const AirDayChip({super.key, required this.date, required this.today});
  final DateTime? date;
  final DateTime today;

  @override
  Widget build(BuildContext context) {
    final isToday = date != null && daysUntil(date!, today) == 0;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: isToday ? Aurora.accent : const Color(0xCC06070B),
        borderRadius: BorderRadius.circular(7),
        border: isToday ? null : Border.all(color: Aurora.hairline),
      ),
      child: Text(airDayLabel(date, today),
          maxLines: 1,
          style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w800,
              color: isToday ? Aurora.bg : Aurora.text)),
    );
  }
}

/// 16:9 card for a rail: artwork, the day on it, and which episode beneath.
class AuroraUpcomingCard extends ConsumerWidget {
  const AuroraUpcomingCard(
      {super.key, required this.entry, required this.width});
  final UpcomingEntry entry;
  final double width;

  static double rowHeight(double width) => width * 9 / 16 + 64;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final h = width * 9 / 16;
    final today = ref.watch(upcomingClockProvider)();
    return AuroraFocusable(
      onActivate: () => openUpcomingEntry(context, ref, entry),
      radius: 12,
      scale: 1.05,
      builder: (context, focused) => SizedBox(
        width: width,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Stack(children: [
              AuroraImage(
                url: entry.backdrop ?? entry.poster,
                width: width,
                height: h,
                fallbackText: entry.title,
              ),
              Positioned(
                  top: 8,
                  left: 8,
                  child: AirDayChip(date: entry.date, today: today)),
            ]),
            const SizedBox(height: 7),
            Text(entry.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: focused ? Aurora.text : Aurora.textDim)),
            Text(entry.episodeLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Aurora.caption),
          ],
        ),
      ),
    );
  }
}
