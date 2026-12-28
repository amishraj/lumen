import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/sources/omdb_service.dart';
import '../data/sources/tmdb_service.dart';
import 'connectivity.dart';

/// Wide artwork for a title whose own [StreamItem.logo] is missing or dead —
/// the same picture its title page shows, from the same on-device metadata.
///
/// Watched by cards only once they know they have nothing else to draw, so a
/// library with good artwork never costs a lookup here.
final titleArtProvider = FutureProvider.autoDispose
    .family<String?, ({String title, bool isShow})>((ref, args) async {
  // A card that failed offline tries again when the network returns.
  ref.watch(isOnlineProvider);
  final keep = ref.keepAlive();

  final tmdb = await ref
      .watch(tmdbDetailProvider(args).future)
      .catchError((Object _) => null);
  var art = tmdb?.backdrop ?? tmdb?.poster;
  if (art == null) {
    final omdb = await ref
        .watch(omdbProvider(args.title).future)
        .catchError((Object _) => null);
    art = omdb?.poster;
  }
  // Hold on to an answer for the session; let a miss be asked again.
  if (art == null) keep.close();
  return art;
});
