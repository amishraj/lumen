import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Full screen for Windows. macOS gives every window a full-screen button for
/// free; Windows has no equivalent, so the runner implements it (see
/// `windows/runner/flutter_window.cpp`) and this is the Dart side.
///
/// F11 toggles from anywhere, Esc leaves.
class DesktopWindow {
  DesktopWindow._();

  static const _channel = MethodChannel('org.lumen.lumen/window');

  static bool get canFullscreen => Platform.isWindows;

  static final ValueNotifier<bool> fullscreen = ValueNotifier<bool>(false);

  static void install() {
    if (!canFullscreen) return;
    HardwareKeyboard.instance.addHandler((event) {
      if (event is! KeyDownEvent) return false;
      if (event.logicalKey == LogicalKeyboardKey.f11) {
        toggle();
        return true;
      }
      if (event.logicalKey == LogicalKeyboardKey.escape && fullscreen.value) {
        unawaited(setFullscreen(false));
        return true;
      }
      return false;
    });
  }

  static void toggle() => unawaited(setFullscreen(!fullscreen.value));

  static Future<void> setFullscreen(bool on) async {
    if (!canFullscreen || fullscreen.value == on) return;
    try {
      await _channel.invokeMethod<void>('setFullscreen', on);
      fullscreen.value = on;
    } catch (_) {/* stay windowed */}
  }
}
