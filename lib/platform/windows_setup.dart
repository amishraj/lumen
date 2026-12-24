import 'dart:io';

import 'package:flutter/services.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Everything Windows needs before the shared app code runs. A no-op on every
/// other platform.
Future<void> initWindows() async {
  if (!Platform.isWindows) return;

  // sqflite has no Windows plugin. The FFI factory speaks the same API over a
  // bundled SQLite (FTS5 included), so the database layer is unchanged.
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  // Dart trusts only the roots already present in the Windows store, but
  // Windows downloads most roots lazily, the first time one of its *own*
  // components needs them. On a fresh PC that surfaces as
  // CERTIFICATE_VERIFY_FAILED on sign-in. Adding Mozilla's bundle on top of
  // the system roots makes HTTPS work from the first launch.
  try {
    final pem = await rootBundle.load('assets/certs/cacert.pem');
    SecurityContext.defaultContext
        .setTrustedCertificatesBytes(pem.buffer.asUint8List());
  } catch (_) {/* the system roots still apply */}
}
