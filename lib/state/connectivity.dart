import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Is there a network right now?
///
/// Deliberately a DNS probe rather than a connectivity plugin. "The Wi-Fi
/// interface is up" is not the question the app has — a plane's cabin network,
/// a hotel captive portal and a dead cell all report a perfectly good
/// interface, and every one of them makes the home page a wall of skeletons.
/// A name lookup answers the question that actually matters: can we reach
/// anything?
///
/// Optimistic by construction: the state starts `true` and only flips after a
/// probe genuinely fails, so a slow first lookup never makes an online app
/// briefly claim it is offline.
class NetworkStatus extends StateNotifier<bool> with WidgetsBindingObserver {
  NetworkStatus() : super(true) {
    WidgetsBinding.instance.addObserver(this);
    unawaited(refresh());
  }

  Timer? _poll;
  bool _probing = false;

  /// Hosts to try, in order. Two independent operators so one provider's
  /// outage is not read as "the user is offline".
  static const _hosts = ['api.trakt.tv', 'api.themoviedb.org'];

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Coming back from the background is the moment connectivity most often
    // changed (walked out of the flat, plane landed, portal signed in).
    if (state == AppLifecycleState.resumed) unawaited(refresh());
  }

  /// Re-probe now. Safe to call from anywhere; concurrent calls collapse.
  Future<bool> refresh() async {
    if (_probing) return state;
    _probing = true;
    try {
      var up = false;
      for (final h in _hosts) {
        try {
          final r = await InternetAddress.lookup(h)
              .timeout(const Duration(seconds: 4));
          if (r.isNotEmpty && r.first.rawAddress.isNotEmpty) {
            up = true;
            break;
          }
        } catch (_) {/* try the next host */}
      }
      _set(up);
      return up;
    } finally {
      _probing = false;
    }
  }

  /// Called by callers that just *observed* the network working or failing, so
  /// the banner reacts to a real request rather than waiting for a poll.
  void reportReachable() => _set(true);

  void reportUnreachable() {
    // One failed request is not proof — a single dead endpoint looks exactly
    // like this. Confirm with a probe before telling the user they're offline.
    unawaited(refresh());
  }

  void _set(bool up) {
    if (!mounted) return;
    if (state != up) state = up;
    // Poll only while down, so the app notices the network returning without
    // costing a wakeup every minute for the 99% of sessions that are online.
    if (up) {
      _poll?.cancel();
      _poll = null;
    } else {
      _poll ??= Timer.periodic(const Duration(seconds: 20), (_) => refresh());
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}

/// `true` while the device can reach the internet. Watch this to decide
/// between the online experience and the offline one — never to decide whether
/// to *attempt* a request (requests are always allowed to try and fail).
final isOnlineProvider =
    StateNotifierProvider<NetworkStatus, bool>((ref) => NetworkStatus());
