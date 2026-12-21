import 'package:bark_beacon/nearby_finder_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const channel = MethodChannel('bark_beacon/nearby');
const flat = [90.0, 1.0, 0.0, true];

final arrow = find.byIcon(Icons.arrow_upward_rounded);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(() {
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => call.method == 'compass' ? true : null,
    );
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));
  Future<void> send(WidgetTester tester, String name, dynamic value) async {
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(MethodCall(name, value)),
      (_) {},
    );
    await tester.pump();
  }

  Future<void> start(WidgetTester t, int signal) async {
    await t.pumpWidget(const MaterialApp(home: NearbyFinderPage()));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), '592560');
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pumpAndSettle();
    for (var i = 0; i < 5; i++) {
      await send(t, 'rssi', signal);
    }
    await send(t, 'heading', flat);
  }

  testWidgets('BLE and a compass never imply a target', (t) async {
    await start(t, -39);
    await send(t, 'guide', 'Reconnecting…');
    expect(find.text('< 1 m'), findsOneWidget);
    expect(find.text('Check around you.'), findsOneWidget);
    expect(arrow, findsNothing);
    expect(find.textContaining('north'), findsNothing);
    expect(find.textContaining('dBm'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await send(t, 'bearing', [300.0, 6.0]);
    expect(arrow, findsNothing);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('GPS subtracts heading and disconnect clears the arrow', (
    t,
  ) async {
    await start(t, -90);
    await send(t, 'bearing', [10.0, 4.0]);
    expect(find.text('Turn left'), findsOneWidget);
    await send(t, 'heading', [350.0, 1.0, 0.0, true]);
    expect(find.text('Turn right'), findsOneWidget);
    await send(t, 'bearing', null);
    expect(arrow, findsNothing);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('Loss of signal clears distance and bearing', (t) async {
    await start(t, -87);
    await send(t, 'bearing', [80.0, 4.0]);
    expect(arrow, findsOneWidget);
    await t.pump(const Duration(seconds: 4));
    await send(t, 'heading', flat);
    expect(arrow, findsNothing);
    expect(find.textContaining('dBm'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('Calibrate a phone pair at 1 and 6 metres', (t) async {
    t.view.physicalSize = const Size(420, 960);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await start(t, -87);
    expect(find.text('About 15 m'), findsOneWidget);
    await t.tap(find.text('Calibrate distance'));
    await t.pump();
    for (final step in {1: -65, 6: -87}.entries) {
      for (var i = 0; i < 5; i++) {
        await send(t, 'rssi', step.value);
      }
      await t.tap(find.text('Measure at ${step.key} m'));
      await t.pump();
      for (var i = 0; i < 24; i++) {
        await send(t, 'rssi', step.value);
        await t.pump(const Duration(milliseconds: 250));
      }
    }
    for (var i = 0; i < 5; i++) {
      await send(t, 'rssi', -87);
    }
    expect(find.text('About 6 m'), findsOneWidget);
    expect(find.text('Use saved calibration'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('Saved calibration only applies if chosen for this pair', (
    t,
  ) async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'readCalibration') return [-65.0, -87.0];
      return call.method == 'compass' ? true : null;
    });
    await start(t, -87);
    expect(find.text('About 15 m'), findsOneWidget);
    final use = find.text('Use saved calibration');
    await t.ensureVisible(use);
    await t.tap(use);
    await t.pumpAndSettle();
    expect(find.text('About 6 m'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
}
