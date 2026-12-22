import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('web shell repairs text-only Flutter scroll regions for keyboard users', () {
    final html = File('web/index.html').readAsStringSync();
    expect(html, contains('repairScrollableSemantics'));
    expect(html, contains("overflowY === 'scroll'"));
    expect(html, contains("setAttribute('tabindex', '0')"));
    expect(html, contains('querySelector(focusableSelector)'));
    expect(html, contains('MutationObserver'));
    expect(html, contains('resize'));
    expect(html, contains("document.createElement('main')"));
    expect(html, contains("main.id = 'app-main'"));
  });
}
