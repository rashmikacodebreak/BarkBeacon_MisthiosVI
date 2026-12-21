import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';

import 'package:bark_beacon/main.dart';

void main() {
  testWidgets('BarkBeacon opens successfully', (WidgetTester tester) async {
    await tester.pumpWidget(const BarkBeaconApp());
    await tester.pump();

    expect(find.byType(MaterialApp), findsOneWidget);
    expect(find.byType(Scaffold), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Open the finder from Home on a small phone and return', (
    t,
  ) async {
    t.view.physicalSize = const Size(360, 640);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    const channel = MethodChannel('bark_beacon/nearby');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => call.method == 'compass' ? true : null,
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await t.pumpWidget(const BarkBeaconApp());
    await t.pumpAndSettle();
    expect(find.text('My Pets'), findsOneWidget);
    await t.tap(find.text('Open finder'));
    await t.pumpAndSettle();
    expect(find.text('Find phone'), findsOneWidget);
    expect(find.text('Show my code'), findsOneWidget);
    await t.pageBack();
    await t.pumpAndSettle();
    expect(find.text('Open finder'), findsOneWidget);
    expect(t.takeException(), isNull);
  });
}
