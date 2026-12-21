import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'nearby_signal.dart';

enum _Mode { find, broadcast }

class NearbyFinderPage extends StatefulWidget {
  const NearbyFinderPage({super.key});

  @override
  State<NearbyFinderPage> createState() => _NearbyFinderPageState();
}

class _NearbyFinderPageState extends State<NearbyFinderPage> {
  static const _channel = MethodChannel('bark_beacon/nearby');
  final _code = TextEditingController();
  Timer? _signalTimeout;
  _Mode? _mode;
  String? _message;
  bool _busy = false;
  bool _compassAvailable = true;
  double? _heading;
  double? _target;
  final _radio = NearbySignal();
  final _clock = Stopwatch()..start();
  DistanceProfile? _saved;
  bool _useSaved = false;
  bool _calibrating = false;
  double? _near;
  Timer? _capture;
  final _readings = <double>[];
  String? _feedback;
  Timer? _expiry;
  double? _suggestion;
  bool _buzzing = false;
  double _turns = 0;
  String? _guide;
  Timer? _bearingTimeout;
  Timer? _pulses;
  bool _muted = false;
  bool _outdoor = false;

  double? get _signal => _radio.filtered;
  double? get _metres => _signal == null
      ? null
      : (_useSaved ? _saved! : DistanceProfile.standard).metres(_signal!);
  bool _flat = false;
  Timer? _poseTimeout;
  bool get _gpsUsable => _target != null && (_metres ?? 0) > 5;
  double? get _direction => _gpsUsable ? _target : _suggestion;
  bool get _canPoint =>
      _mode == _Mode.find &&
      !_calibrating &&
      (_metres ?? 0) >= 1 &&
      _direction != null &&
      _heading != null &&
      _flat &&
      _compassAvailable;

  void _aim() {
    if (!_canPoint) return;
    final desired = (_direction! - _heading!) / 360;
    _turns += (desired - _turns + 0.5) % 1 - 0.5;
  }

  String get _guidance {
    if (_calibrating && _signal == null) return 'Waiting for a signal…';
    if (_calibrating) return 'Keep both phones at the same height.';
    if (!_compassAvailable) return 'Watch the distance as you walk.';
    if ((_metres ?? 100) < 1) return 'Check around you.';
    if (!_flat) return 'Hold your phone flat.';
    if (_heading == null) return 'Move away from metal and try again.';
    return 'Walk a few steps with your phone pointing ahead.';
  }

  Future<void> _loadCalibration() async {
    try {
      final pair = await _channel.invokeListMethod<num>('readCalibration');
      if (mounted && pair != null && pair.length == 2) {
        setState(
          () => _saved = DistanceProfile.fit(
            pair.first.toDouble(),
            pair.last.toDouble(),
          ),
        );
      }
    } on PlatformException {
      // Searching still works with the standard profile.
    }
  }

  void _calibrate(bool active) {
    _capture?.cancel();
    _capture = null;
    _near = null;
    _feedback = null;
    _calibrating = active;
    _readings.clear();
    _clearWalk();
    _syncPulses();
  }

  void _clearWalk() {
    _expiry?.cancel();
    _suggestion = null;
    _radio.reset();
  }

  void _measure() {
    _readings.clear();
    setState(() {
      _feedback = null;
      _capture = Timer(const Duration(seconds: 6), () {
        setState(() {
          _capture = null;
          final reading = referenceReading(_readings);
          if (reading == null) {
            _feedback = 'Signal unclear. Hold still and try again.';
          } else if (_near == null) {
            _near = reading;
          } else {
            final profile = DistanceProfile.fit(_near!, reading);
            if (profile == null) {
              _near = null;
              _feedback = 'Readings didn’t match. Try again in an open space.';
              return;
            }
            _saved = profile;
            _useSaved = true;
            _calibrate(false);
            _feedback = 'Distance adjusted for these phones.';
            unawaited(_save(profile, _session));
          }
        });
      });
    });
  }

  Future<void> _save(DistanceProfile profile, int session) async {
    try {
      await _channel.invokeMethod<void>('saveCalibration', {
        'near': profile.near,
        'far': profile.far,
      });
    } on PlatformException {
      if (mounted && session == _session) {
        setState(() => _feedback = 'Adjusted for this search only.');
      }
    }
  }

  Widget _settings() {
    final step = _near == null ? '1 m' : '6 m';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_calibrating) ...[
          const SizedBox(height: 16),
          Text(
            _capture == null
                ? 'Place the phones $step apart with a clear path between them.'
                : 'Hold still for 6 seconds…',
            textAlign: TextAlign.center,
          ),
          if (_capture == null)
            FilledButton(
              onPressed: _signal == null ? null : _measure,
              child: Text('Measure at $step'),
            )
          else
            const LinearProgressIndicator(),
          TextButton(
            onPressed: () => setState(() => _calibrate(false)),
            child: const Text('Cancel'),
          ),
        ] else ...[
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Vibrate within 5 m'),
            value: !_muted,
            onChanged: (enabled) {
              setState(() => _muted = !enabled);
              _syncPulses();
            },
          ),
          if (_saved != null)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Use saved calibration'),
              subtitle: const Text(
                'For the same two phones in the same roles.',
              ),
              value: _useSaved,
              onChanged: (value) {
                setState(() {
                  _useSaved = value;
                  _feedback = null;
                  _aim();
                });
                _syncPulses();
              },
            ),
          if (_saved == null && _signal != null)
            const Text(
              'For a better estimate, calibrate these phones once.',
              textAlign: TextAlign.center,
            ),
          TextButton.icon(
            onPressed: _signal == null
                ? null
                : () => setState(() => _calibrate(true)),
            icon: const Icon(Icons.straighten),
            label: const Text('Calibrate distance'),
          ),
        ],
        if (_feedback != null) Text(_feedback!, textAlign: TextAlign.center),
      ],
    );
  }

  Future<void> _haptic(String method) async {
    try {
      await _channel.invokeMethod<void>(method);
    } on PlatformException {
      // Distance and navigation remain usable on devices without vibration.
    }
  }

  void _syncPulses() {
    final close =
        !_muted &&
        !_calibrating &&
        _mode == _Mode.find &&
        (_metres ?? 100) <= (_buzzing ? 5.5 : 5);
    _buzzing = close;
    if (close && _pulses == null) {
      unawaited(_haptic('buzz'));
      _pulses = Timer.periodic(const Duration(milliseconds: 3200), (_) {
        unawaited(_haptic('buzz'));
      });
    } else if (!close && _pulses != null) {
      _pulses?.cancel();
      _pulses = null;
      unawaited(_haptic('quiet'));
    }
  }

  int _session = 0;

  bool get _supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    if (_supported) {
      _channel.setMethodCallHandler(_onEvent);
      unawaited(_openCompass());
      unawaited(_loadCalibration());
    }
  }

  Future<void> _openCompass() async {
    try {
      final available = await _channel.invokeMethod<bool>('compass');
      if (mounted) setState(() => _compassAvailable = available == true);
    } on PlatformException {
      if (mounted) setState(() => _compassAvailable = false);
    }
  }

  Future<void> _onEvent(MethodCall event) async {
    if (!mounted) return;
    switch (event.method) {
      case 'heading':
        if (_mode != _Mode.find) return;
        final pose = event.arguments as List;
        final next = (pose[0] as num).toDouble();
        _poseTimeout?.cancel();
        setState(() {
          _heading = pose[3] == true && next.isFinite ? next : null;
          _flat = (pose[1] as num) > 0.78;

          _aim();
        });
        _poseTimeout = Timer(const Duration(seconds: 2), () {
          setState(() {
            _heading = null;
            _flat = false;
          });
        });
      case 'motion':
        if (_mode == _Mode.find && !_calibrating) {
          _radio.motion(_clock.elapsedMilliseconds);
        }
      case 'guide':
        if (_mode != null) setState(() => _guide = event.arguments as String);
      case 'bearing':
        if (_mode != _Mode.find) return;
        _bearingTimeout?.cancel();
        final values = event.arguments as List?;
        setState(() {
          _target = (values?[0] as num?)?.toDouble();

          if (values != null) _guide = null;
          _aim();
        });
        if (values != null) {
          _bearingTimeout = Timer(const Duration(seconds: 4), () {
            setState(() {
              _target = null;
              _aim();
            });
          });
        }
      case 'rssi':
        if (_mode != _Mode.find) return;
        final sample = (event.arguments as num).toDouble();
        if (!sample.isFinite || sample >= 0 || sample < -120) return;
        setState(() {
          if (_capture != null) _readings.add(sample);
          final now = _clock.elapsedMilliseconds;
          _radio.add(sample, now, _flat && !_calibrating ? _heading : null);
          _suggestion = _radio.direction(now);
          if (_suggestion != null && !(_expiry?.isActive ?? false)) {
            _expiry = Timer.periodic(const Duration(milliseconds: 250), (
              timer,
            ) {
              if (_radio.direction(_clock.elapsedMilliseconds) == null) {
                timer.cancel();
                setState(() => _suggestion = null);
              }
            });
          }
          _message = null;
          _aim();
        });
        _syncPulses();
        _signalTimeout?.cancel();
        _signalTimeout = Timer(const Duration(seconds: 3), () {
          setState(() {
            _clearWalk();
            if (_capture != null) {
              _capture?.cancel();
              _capture = null;
              _feedback = 'Signal lost. Try again when the phone reconnects.';
            }
            _target = null;
            _aim();
            _message = null;
          });
          _syncPulses();
        });
      case 'radioStopped':
        _reset(event.arguments as String);
    }
  }

  void _reset([String? message]) {
    _signalTimeout?.cancel();
    _poseTimeout?.cancel();
    _bearingTimeout?.cancel();
    _expiry?.cancel();
    _capture?.cancel();
    _session++;
    setState(() {
      _mode = null;
      _useSaved = false;
      _calibrate(false);
      _outdoor = false;
      _heading = null;
      _flat = false;

      _turns = 0;
      _target = null;
      _guide = null;

      _message = message;
      _busy = false;
    });
    _syncPulses();
  }

  Future<void> _start(_Mode mode) async {
    if (_busy || _mode != null) return;
    if (mode == _Mode.broadcast) {
      _code.text = math.Random.secure()
          .nextInt(1000000)
          .toString()
          .padLeft(6, '0');
    }
    if (!RegExp(r'^\d{6}$').hasMatch(_code.text)) {
      setState(() => _message = 'Enter the six digits from the other phone.');
      return;
    }
    FocusScope.of(context).unfocus();
    final session = ++_session;
    setState(() {
      _busy = true;
      _mode = mode;
      _message = null;
    });
    try {
      await _channel.invokeMethod<void>(mode.name, {
        'code': _code.text,
        'outdoor': _outdoor,
      });
      if (mounted && session == _session) setState(() => _busy = false);
    } on PlatformException catch (error) {
      if (mounted && session == _session) _reset(error.message);
    }
  }

  Future<void> _stop() async {
    _reset();
    await _channel.invokeMethod<void>('stop');
  }

  @override
  void dispose() {
    _signalTimeout?.cancel();
    _poseTimeout?.cancel();
    _bearingTimeout?.cancel();
    _pulses?.cancel();
    _expiry?.cancel();
    _capture?.cancel();
    if (_supported) {
      _channel.setMethodCallHandler(null);
      unawaited(_channel.invokeMethod<void>('close'));
    }
    _code.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final signal = _signal;
    final metres = _metres;
    final proximity = metres;
    final close = proximity != null && proximity <= 5;
    final nearby = proximity != null && proximity <= 10;
    final accent = close
        ? const Color(0xFF57E3A2)
        : nearby
        ? const Color(0xFFFFB500)
        : const Color(0xFFB3D6FF);
    final distance = metres == null
        ? '—'
        : metres < 1
        ? '< 1 m'
        : metres >= 100
        ? '100+ m'
        : 'About ${metres.round()} m';
    final aligned = (_turns - _turns.round()).abs() < 15 / 360;
    final delta = (_turns % 1 * 360 + 180) % 360 - 180;
    final hint = _canPoint
        ? (aligned
              ? 'Straight ahead'
              : delta.abs() > 150
              ? 'Turn around'
              : delta > 0
              ? 'Turn right'
              : 'Turn left')
        : _guidance;
    final broadcast = _mode == _Mode.broadcast;
    final finding = _mode == _Mode.find;

    return Scaffold(
      appBar: AppBar(title: const Text('Nearby Finder')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: ListView(
              padding: const EdgeInsets.all(20),
              children: [
                if (!_supported)
                  const Text('Nearby Finder is available on Android.')
                else ...[
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 300),
                    padding: const EdgeInsets.symmetric(
                      vertical: 22,
                      horizontal: 12,
                    ),
                    decoration: BoxDecoration(
                      color: close
                          ? const Color(0xFF073C33)
                          : nearby
                          ? const Color(0xFF432B0A)
                          : const Color(0xFF071E3E),
                      borderRadius: BorderRadius.circular(28),
                    ),
                    child: Column(
                      children: [
                        Text(
                          broadcast
                              ? 'YOUR CODE'
                              : close
                              ? 'VERY CLOSE'
                              : nearby
                              ? 'NEARBY'
                              : finding
                              ? (signal == null ? 'SEARCHING' : 'IN RANGE')
                              : 'BARKBEACON',
                          style: TextStyle(
                            color: accent,
                            fontWeight: FontWeight.w700,
                            letterSpacing: 2,
                          ),
                        ),
                        const SizedBox(height: 16),
                        SizedBox.square(
                          dimension: finding ? 178 : 68,
                          child: Center(
                            child: finding
                                ? Semantics(
                                    label: _canPoint ? hint : 'Distance only',
                                    child: Container(
                                      width: 164,
                                      height: 164,
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        border: Border.all(
                                          color: accent.withValues(alpha: 0.4),
                                        ),
                                      ),
                                      alignment: Alignment.center,
                                      child: _canPoint
                                          ? AnimatedRotation(
                                              turns: _turns,
                                              duration: const Duration(
                                                milliseconds: 140,
                                              ),
                                              child: Icon(
                                                Icons.arrow_upward_rounded,
                                                size: 102,
                                                color: accent,
                                              ),
                                            )
                                          : Icon(
                                              Icons.location_searching_rounded,
                                              size: 42,
                                              color: accent,
                                            ),
                                    ),
                                  )
                                : _logo(accent),
                          ),
                        ),
                        if (_canPoint)
                          Text(
                            _gpsUsable ? 'Toward phone' : 'Suggested direction',
                            style: const TextStyle(color: Colors.white70),
                          ),
                        const SizedBox(height: 8),
                        if (_mode != null)
                          Text(
                            broadcast ? _code.text : distance,
                            style: TextStyle(
                              color: accent,
                              fontSize: 40,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        if (broadcast)
                          const Text(
                            'Keep this screen open',
                            style: TextStyle(color: Colors.white70),
                          ),
                        if (finding) ...[
                          const SizedBox(height: 12),
                          Text(
                            signal == null && !_calibrating
                                ? 'Looking for the other phone…'
                                : hint,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 17,
                            ),
                          ),
                          if (_outdoor &&
                              _guide != null &&
                              !_canPoint &&
                              !_calibrating)
                            Text(
                              _guide!,
                              textAlign: TextAlign.center,
                              style: const TextStyle(color: Colors.white70),
                            ),
                          if (signal != null) ...[
                            const SizedBox(height: 12),
                            Text(
                              'Signal  ${signal.round()} dBm',
                              style: const TextStyle(color: Colors.white70),
                            ),
                          ],
                        ],
                      ],
                    ),
                  ),
                  if (broadcast)
                    Padding(
                      padding: const EdgeInsets.only(top: 16),
                      child: Text(
                        _guide ?? 'Enter this code on the other phone. Only share it with someone you trust.',
                      ),
                    ),
                  if (finding) _settings(),
                  if (_mode == null)
                    const Padding(
                      padding: EdgeInsets.only(top: 16),
                      child: Text(
                        'Turn on Bluetooth on both phones. Tap “Show my code” on the other phone, then enter its code here.',
                      ),
                    ),
                  if (_message != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(
                        _message!,
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                    ),
                  const SizedBox(height: 24),
                  if (_mode == null) ...[
                    TextField(
                      controller: _code,
                      keyboardType: TextInputType.number,
                      inputFormatters: [
                        FilteringTextInputFormatter.digitsOnly,
                        LengthLimitingTextInputFormatter(6),
                      ],
                      decoration: const InputDecoration(
                        labelText: 'Six-digit code',
                        border: OutlineInputBorder(),
                      ),
                      onSubmitted: (_) => _start(_Mode.find),
                    ),
                    const SizedBox(height: 12),
                    FilledButton(
                      onPressed: () => _start(_Mode.find),
                      child: const Text('Find phone'),
                    ),
                    OutlinedButton(
                      onPressed: () => _start(_Mode.broadcast),
                      child: const Text('Show my code'),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Outdoor directions'),
                      subtitle: const Text('Use location with a paired phone.'),
                      value: _outdoor,
                      onChanged: (value) => setState(() => _outdoor = value),
                    ),
                  ] else
                    OutlinedButton(
                      onPressed: _busy ? null : _stop,
                      child: Text(_busy ? 'Starting…' : 'Stop'),
                    ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _logo(Color accent) => Container(
    width: 48,
    height: 48,
    padding: const EdgeInsets.all(3),
    decoration: BoxDecoration(
      color: Colors.white,
      shape: BoxShape.circle,
      border: Border.all(color: accent, width: 3),
    ),
    child: ClipOval(
      child: Image.asset(
        'assets/images/barkbeacon_icon.png',
        fit: BoxFit.contain,
        semanticLabel: 'BarkBeacon',
      ),
    ),
  );
}
