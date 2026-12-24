import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/platform/app_storage.dart';

void main() {
  test('Windows drive letters are not mistaken for a URL scheme', () {
    expect(isLocalMediaPath(r'C:\Users\a\AppData/downloads/x.mkv'), isTrue);
    expect(isLocalMediaPath('D:/films/x.mkv'), isTrue);
  });

  test('POSIX paths and file: urls are local', () {
    expect(isLocalMediaPath('/var/mobile/downloads/x.mp4'), isTrue);
    expect(isLocalMediaPath('file:///x.mp4'), isTrue);
  });

  test('network streams are not', () {
    expect(isLocalMediaPath('http://host:8080/live/u/p/1.ts'), isFalse);
    expect(isLocalMediaPath('https://host/x.mkv'), isFalse);
    expect(isLocalMediaPath(''), isFalse);
  });
}
