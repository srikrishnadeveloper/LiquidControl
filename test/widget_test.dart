import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';

import 'package:liquid_control/main.dart';

void main() {
  testWidgets('shows loading then a clear unsupported-platform error outside Windows demo mode', (WidgetTester tester) async {
    await tester.pumpWidget(const LiquidControlApp());
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('WMI Not Available'), findsOneWidget);
    expect(find.textContaining('Windows Clevo WMI is required'), findsOneWidget);
    await tester.runAsync(() => GoogleFonts.pendingFonts());
    await tester.pump();
  });
}
