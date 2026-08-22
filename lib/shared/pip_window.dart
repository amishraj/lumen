import 'dart:io' show Platform;

import 'package:flutter/services.dart';

/// Window-level picture-in-picture, macOS only.
///
/// Why this and not system PiP: video is rendered by libmpv into a Flutter
/// texture, so there is no `AVPlayerLayer` or `AVSampleBufferDisplayLayer` for
/// `AVPictureInPictureController` to adopt — on macOS *or* iOS. Faking one
/// means pumping decoded mpv frames into a sample-buffer layer, which
/// media_kit exposes no hook for.
///
/// macOS has a second route to the same outcome: any window can float above
/// other applications. So PiP shrinks the real Lumen window into a small,
/// resizable, always-on-top panel — you switch to another app and it keeps
/// playing on top. See `macos/Runner/MainFlutterWindow.swift`.
///
/// iOS has no equivalent: an app cannot draw above other apps, and system PiP
/// is the only mechanism. There, [supported] is false and the miniplayer stays
/// the in-app floating card (which still works while you browse Lumen).
class PipWindow {
  PipWindow._();

  static const _channel = MethodChannel('org.lumen.lumen/window');

  /// True only where a floating OS window is actually achievable.
  static bool get supported => Platform.isMacOS;

  /// True while the window is currently shrunk into its floating state.
  static bool get active => _active;
  static bool _active = false;

  /// Shrink the window to a floating always-on-top panel. Returns false when
  /// the platform refused, so the caller can fall back to the in-app card
  /// rather than leaving the user with a minimized player and no window.
  static Future<bool> enter({double width = 480, double height = 270}) async {
    if (!supported) return false;
    try {
      final ok = await _channel.invokeMethod<bool>(
              'enterPip', {'width': width, 'height': height}) ??
          false;
      _active = ok;
      return ok;
    } catch (_) {
      _active = false;
      return false;
    }
  }

  /// Restore the window to the size, position and level it had before [enter].
  static Future<void> exit() async {
    if (!supported || !_active) return;
    _active = false;
    try {
      await _channel.invokeMethod<bool>('exitPip');
    } catch (_) {/* the window is already whatever it is */}
  }

  /// Start an AppKit window drag from the current mouse event. Flutter's view
  /// consumes mouse events, so `isMovableByWindowBackground` never fires by
  /// itself — this hands the event back to AppKit's drag loop.
  static Future<void> drag() async {
    if (!supported || !_active) return;
    try {
      await _channel.invokeMethod<bool>('dragWindow');
    } catch (_) {/* dragging is a nicety, never a failure path */}
  }
}

// ---------------------------------------------------------------------------
// Settings-backed feature flags (a dev switch while this is being shaken out).
// ---------------------------------------------------------------------------

/// Whether picture-in-picture is offered at all. Device-local, defaults ON on
/// the platforms that have it, and exposed in Settings → Developer so it can be
/// turned off if it misbehaves without shipping a new build.
const String kPipEnabledKey = 'pip_enabled';

/// macOS: whether minimizing shrinks the whole window into a floating panel
/// (true cross-app PiP) or keeps the in-app corner card. Ignored elsewhere.
const String kPipFloatWindowKey = 'pip_float_window';
