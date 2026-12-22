import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('web shell places the Flutter host inside a main landmark', () {
    final html = File('web/index.html').readAsStringSync();
    expect(html, contains("document.createElement('main')"));
    expect(html, contains("main.id = 'app-main'"));
    expect(html, contains("document.querySelector('flutter-view')"));
    expect(html, contains('main.appendChild(host)'));
    expect(html, contains('landmarkObserver.observe(document.body'));
  });
}
