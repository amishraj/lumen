import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/models.dart';
import '../../shared/smooth_scroll.dart';
import '../../state/archive.dart';
import '../aurora_navigation.dart';
import '../aurora_theme.dart';
import '../widgets/aurora_buttons.dart';
import '../widgets/aurora_cards.dart';

/// Everything finished: shows, then movies, newest first.
///
/// What the "Archive ›" header on My Stuff opens. See lib/state/archive.dart
/// for what puts a title here and what takes it out again.
class AuroraArchiveScreen extends ConsumerWidget {
  const AuroraArchiveScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final margin = Aurora.margin(context);
    final items = ref.watch(archivedItemsProvider);
    final all = items.valueOrNull ?? const <StreamItem>[];
    final sections = [
      for (final (title, kind) in const [
        ('Shows', StreamKind.series),
        ('Movies', StreamKind.movie),
      ])
        (title, [for (final it in all) if (it.kind == kind) it]),
    ].where((s) => s.$2.isNotEmpty).toList();

    return Scaffold(
      backgroundColor: Aurora.bg,
      body: LayoutBuilder(builder: (context, box) {
        const gap = 18.0;
        final avail = box.maxWidth - margin * 2;
        final cols = (avail / 260).floor().clamp(2, 6);
        final cellW = (avail - (cols - 1) * gap) / cols;

        return SmoothScrollArea(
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
                      child: Text('Archive',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Aurora.display.copyWith(
                              fontSize: Aurora.isCompact(context) ? 24 : 30)),
                    ),
                  ]),
                ),
              ),
            ),
            if (sections.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: items.isLoading
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : const Text('Movies and shows you finish land here.',
                          style: TextStyle(color: Aurora.textFaint)),
                ),
              ),
            for (final (i, (title, list)) in sections.indexed) ...[
              SliverToBoxAdapter(
                child: Padding(
                  padding:
                      EdgeInsets.fromLTRB(margin, i == 0 ? 10 : 34, margin, 12),
                  child: Text(title, style: Aurora.shelfTitle),
                ),
              ),
              SliverPadding(
                padding: EdgeInsets.symmetric(horizontal: margin),
                sliver: SliverGrid(
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: cols,
                    crossAxisSpacing: gap,
                    mainAxisSpacing: 20,
                    mainAxisExtent: cellW * 9 / 16 + 12,
                  ),
                  delegate: SliverChildBuilderDelegate(
                    (context, n) => AuroraWideCard(
                      item: list[n],
                      width: cellW,
                      autofocus: i == 0 && n == 0,
                      onTap: () => openAuroraItem(context, ref, list[n]),
                    ),
                    childCount: list.length,
                  ),
                ),
              ),
            ],
            SliverToBoxAdapter(
              child: SizedBox(height: Aurora.bottomPad(context)),
            ),
          ]),
        );
      }),
    );
  }
}

void openArchive(BuildContext context) {
  Navigator.of(context).push(MaterialPageRoute(
    builder: (_) => const AuroraArchiveScreen(),
  ));
}
