import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

int pngDimension(List<int> bytes, int offset) {
  return (bytes[offset] << 24) |
      (bytes[offset + 1] << 16) |
      (bytes[offset + 2] << 8) |
      bytes[offset + 3];
}

void main() {
  test('social preview metadata points at canonical branded evidence image', () {
    final html = File('web/index.html').readAsStringSync();
    expect(
      html,
      contains('property="og:image" content="https://liquidcontrol.appwrite.network/og-image.png"'),
    );
    expect(html, contains('property="og:image:width" content="1200"'));
    expect(html, contains('property="og:image:height" content="630"'));
    expect(html, contains('name="twitter:card" content="summary_large_image"'));

    final bytes = File('web/og-image.png').readAsBytesSync();
    expect(bytes.length, greaterThan(50000), reason: 'the preview should carry real product-interface evidence, not a near-empty placeholder');
    expect(bytes.sublist(0, 8), equals(const [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]));
    expect(pngDimension(bytes, 16), 1200);
    expect(pngDimension(bytes, 20), 630);
  });
}
