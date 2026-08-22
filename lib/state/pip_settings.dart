import 'dart:io' show Platform;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../shared/device_class.dart';
import '../shared/pip_window.dart';
import 'providers.dart';

/// Bumped whenever a PiP preference changes so every watcher re-reads.
final pipRevProvider = StateProvider<int>((ref) => 0);

/// Is picture-in-picture offered on this device at all?
///
/// Never on a TV: there is nothing to multitask with, and the card would just
/// be an unreachable pointer-only widget floating over the 10-foot UI.
bool get pipPlatformSupported =>
    !DeviceClass.isTv && (Platform.isMacOS || Platform.isIOS);

/// User-facing switch (Settings → Developer). Defaults on where supported.
final pipEnabledProvider = FutureProvider<bool>((ref) async {
  ref.watch(pipRevProvider);
  if (!pipPlatformSupported) return false;
  final repo = await ref.watch(repositoryProvider.future);
  return (await repo.getSetting(kPipEnabledKey) ?? 'true') == 'true';
});

/// macOS only: shrink the real window into a floating always-on-top panel
/// rather than showing the in-app corner card. This is the setting that makes
/// PiP survive switching to another application.
final pipFloatWindowProvider = FutureProvider<bool>((ref) async {
  ref.watch(pipRevProvider);
  if (!PipWindow.supported) return false;
  final repo = await ref.watch(repositoryProvider.future);
  return (await repo.getSetting(kPipFloatWindowKey) ?? 'true') == 'true';
});

Future<void> setPipSetting(WidgetRef ref, String key, bool value) async {
  final repo = await ref.read(repositoryProvider.future);
  await repo.setSetting(key, value ? 'true' : 'false');
  ref.read(pipRevProvider.notifier).state++;
}
