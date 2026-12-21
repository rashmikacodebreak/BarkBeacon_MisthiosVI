import 'package:bark_beacon/nearby_signal.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Two-point fit and noisy reference samples', () {
    final fit = DistanceProfile.fit(-65, -87)!;
    expect(fit.metres(-65), 1);
    expect(fit.metres(-87), 6);
    expect(fit.metres(-76), closeTo(2.45, 0.01));
    expect(DistanceProfile.fit(-70, -73), isNull);
    expect(DistanceProfile.fit(-81, -60), isNull);
    expect(referenceReading([-52]), isNull);
    expect(
      referenceReading([...List.filled(6, -60.0), ...List.filled(6, -85.0)]),
      isNull,
    );
    expect(referenceReading([...List.filled(10, -65.0), -110]), -65);
  });

  test('Single spikes and stationary changes cannot create a direction', () {
    final radio = NearbySignal();
    for (int i = 0; i < 30; i++) {
      radio.add(
        i == 10
            ? -100
            : i > 15
            ? -59
            : -80,
        i * 150,
        90,
      );
      if (i == 11) expect(radio.filtered, -80);
    }
    expect(radio.direction(4500), isNull);
  });

  for (final improving in [true, false]) {
    test('Straight walk, improving=$improving, wrap and expiry', () {
      final radio = NearbySignal();
      for (int i = 0; i < 5; i++) {
        radio.add(-75, 100 * i, 359);
      }
      for (int i = 0; i < 13; i++) {
        final now = 500 + i * 250;
        radio.motion(now);
        radio.add(
          i < 3
              ? -75
              : improving
              ? -63
              : -87,
          now,
          i.isEven ? 359 : 1,
        );
      }
      expect(radio.direction(3500), improving ? 359 : 179);
      expect(radio.direction(10000), isNull);
      radio.reset();
      expect(radio.filtered, isNull);
    });
  }
}
