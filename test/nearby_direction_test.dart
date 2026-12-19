import 'package:bark_beacon/nearby_finder_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const channel = MethodChannel('bark_beacon/nearby');
const flat = [90.0, 1.0, 0.0, true];
const portrait = [90.0, 0.0, 1.0, true];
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
    await send(t, 'rssi', signal);
    await send(t, 'heading', flat);
  }

  testWidgets('BLE and a compass never imply a target', (t) async {
    await start(t, -39);
    await send(t, 'guide', 'Reconnecting…');
    expect(find.text('< 1 m'), findsOneWidget);
    expect(find.text('Distance only'), findsOneWidget);
    expect(arrow, findsNothing);
    expect(find.textContaining('north'), findsNothing);
    expect(find.textContaining('dBm'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await send(t, 'bearing', [300.0, 6.0]);
    expect(arrow, findsNothing);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('UWB left, right and loss of direction', (t) async {
    await start(t, -39);
    await send(t, 'precision', [0.7, -55.0]);
    expect(arrow, findsNothing);
    await send(t, 'heading', portrait);
    expect(arrow, findsOneWidget);
    expect(find.text('Turn left'), findsOneWidget);
    await send(t, 'precision', [0.9, 45.0]);
    expect(find.text('Turn right'), findsOneWidget);
    await send(t, 'precision', [0.9, null]);
    expect(arrow, findsNothing);
    expect(find.text('0.9 m'), findsOneWidget);
    await send(t, 'precision', [1.1, 0.0]);
    expect(find.text('Straight ahead'), findsOneWidget);
    await send(t, 'precision', null);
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
  testWidgets('Stale UWB cannot keep pointing', (t) async {
    await start(t, -68);
    await send(t, 'heading', portrait);
    await send(t, 'precision', [3.0, 20.0]);
    expect(arrow, findsOneWidget);
    await t.pump(const Duration(seconds: 3));
    await send(t, 'heading', portrait);
    expect(arrow, findsNothing);
    await t.pumpWidget(const SizedBox());
  });
}
