import 'dart:math' as math;

/// A two-point fit to the log-distance model for this phone pair.
class DistanceProfile {
  const DistanceProfile._(this.near, this.far);
  final double near;
  final double far;
  static final standard = DistanceProfile._(
    -59,
    -59 - 24 * math.log(6) / math.ln10,
  );

  static DistanceProfile? fit(double near, double far) {
    final drop = near - far;
    if (!near.isFinite ||
        !far.isFinite ||
        near > -15 ||
        far < -115 ||
        drop < 8 ||
        drop > 40) {
      return null;
    }
    return DistanceProfile._(near, far);
  }

  double metres(double signal) =>
      math.pow(6, (near - signal) / (near - far)).clamp(0.2, 100).toDouble();
}

double _median(List<double> values) {
  final sorted = values.toList()..sort();
  final mid = sorted.length ~/ 2;
  return (sorted[mid] + sorted[(sorted.length - 1) ~/ 2]) / 2;
}

/// Discard isolated fades and reject a moving or unstable reference.
double? referenceReading(List<double> values) {
  if (values.length < 10) return null;
  final mid = _median(values);
  final spread = _median([for (final v in values) (v - mid).abs()]);
  final half = values.length ~/ 2;
  if (spread > 3 ||
      (_median(values.sublist(0, half)) - _median(values.sublist(half))).abs() >
          4) {
    return null;
  }
  return mid;
}

class NearbySignal {
  final _samples = <double>[];
  double? filtered;
  double? _start;
  double? _course;
  int _since = 0;
  int _motions = 0;
  int _lastMotion = -10000;
  int _lastReading = -10000;
  double? _suggestion;
  int _expires = 0;
  int _votes = 0;

  double? direction(int now) => now < _expires ? _suggestion : null;

  void reset() {
    _samples.clear();
    filtered = null;
    _suggestion = null;
    _lastMotion = -10000;
    _endWalk();
  }

  void _endWalk() {
    _start = _course = null;
    _motions = _votes = 0;
  }

  void motion(int now) {
    if (now - _lastMotion > 1200) _endWalk();
    _lastMotion = now;
    _motions++;
  }

  // Headings are useful only while walking forward with the phone flat.
  // Compare a straight stretch of movement with its starting signal.
  void add(double value, int now, double? heading) {
    if (now - _lastReading > 2000) reset();
    _lastReading = now;
    _samples.add(value);
    if (_samples.length > 5) _samples.removeAt(0);
    if (_samples.length < 3) return;
    final median = _median(_samples);
    filtered = filtered == null
        ? median
        : filtered! + (median - filtered!) * 0.4;
    if (heading == null || now - _lastMotion > 1200) {
      _endWalk();
      return;
    }
    if (_course == null ||
        ((heading - _course! + 180) % 360 - 180).abs() > 25 ||
        now - _since > 6000) {
      _course = heading;
      _since = now;
      _start = filtered;
      _motions = 1;
      _votes = 0;
      return;
    }
    if (now - _since < 1600 || _motions < 4) return;
    final change = filtered! - _start!;
    if (change.abs() < 5) {
      _votes = 0;
      return;
    }
    // Weaker means retrace the path. Neither case measures the tag bearing.
    final sign = change > 0 ? 1 : -1;
    _votes = _votes * sign > 0 ? _votes + sign : sign;
    if (_votes.abs() >= 3) {
      _suggestion = (_course! + (sign > 0 ? 0 : 180)) % 360;
      _expires = now + 5500;
      _endWalk();
    }
  }
}
