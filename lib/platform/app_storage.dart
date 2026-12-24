import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// Where the database, downloads and (on Windows) the credential vault live.
///
/// Everywhere but Windows this is the application support directory, exactly
/// as before. On Windows that call resolves to *Roaming* AppData, which
/// managed PCs copy across the network at sign-in — wrong for a channel
/// database, let alone gigabytes of films. path_provider's "cache" directory
/// is `%LOCALAPPDATA%\Lumen\Lumen`: despite the name nothing on Windows
/// purges it, and it is the conventional home for large per-user app data.
Future<Directory> appDataDirectory() => Platform.isWindows
    ? getApplicationCacheDirectory()
    : getApplicationSupportDirectory();

/// Whether [url] (whatever was handed to libmpv) is a file on this device.
///
/// A Windows path parses as a URI whose *scheme* is the drive letter
/// (`C:\…` → `c`), so a one-letter scheme is a drive, not a protocol.
bool isLocalMediaPath(String url) {
  if (url.isEmpty) return false;
  if (RegExp(r'^[A-Za-z]:[\\/]').hasMatch(url)) return true;
  final scheme = Uri.tryParse(url)?.scheme ?? '';
  return scheme.isEmpty || scheme == 'file';
}
