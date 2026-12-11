import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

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
  double? _uncertainty;
  double _turns = 0;
  String? _guide;
  Timer? _bearingTimeout;
  Timer? _pulses;
  bool _muted = false;

  double? get _metres => _signal == null
      ? null
      : math.pow(10, (-59 - _signal!) / 24).clamp(0.2, 100).toDouble();

  bool get _canPoint => _heading != null && _target != null &&
      _signal != null && _metres! > (_uncertainty ?? double.infinity);

  void _aim() {
    if (_heading == null || _target == null) return;
    final desired = (_target! - _heading!) / 360;
    _turns += (desired - _turns + 0.5) % 1 - 0.5;
  }

  Future<void> _haptic(String method) async {
    try {
      await _channel.invokeMethod<void>(method);
    } on PlatformException {
      // Distance and navigation remain usable on devices without vibration.
    }
  }

  void _syncPulses() {
    final close = !_muted && _mode == _Mode.find && (_metres ?? 100) <= 5;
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
  double? _signal;
  int _session = 0;

  bool get _supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    if (_supported) {
      _channel.setMethodCallHandler(_onEvent);
      unawaited(_openCompass());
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
        final next = (event.arguments as num).toDouble();
        setState(() {
          _heading = next;
          _aim();
        });
      case 'guide':
        if (_mode != null) setState(() => _guide = event.arguments as String);
      case 'bearing':
        if (_mode != _Mode.find) return;
        _bearingTimeout?.cancel();
        final values = event.arguments as List?;
        setState(() {
          _target = (values?[0] as num?)?.toDouble();
          _uncertainty = (values?[1] as num?)?.toDouble();
          if (values != null) _guide = null;
          _aim();
        });
        if (values != null) {
          _bearingTimeout = Timer(const Duration(seconds: 4), () {
            setState(() {
              _target = null;
              _guide = 'Waiting for a fresh direction…';
            });
          });
        }
      case 'rssi':
        if (_mode != _Mode.find) return;
        final sample = (event.arguments as num).toDouble();
        if (sample >= 0 || sample < -120) return;
        setState(() {
          _signal = _signal == null ? sample : _signal! * 0.8 + sample * 0.2;
          _message = null;
        });
        _syncPulses();
        _signalTimeout?.cancel();
        _signalTimeout = Timer(const Duration(seconds: 5), () {
          setState(() {
            _signal = null;
            _target = null;
            _message = 'Signal lost. Move closer to the broadcasting phone.';
          });
          _syncPulses();
        });
      case 'radioStopped':
        _reset(event.arguments as String);
    }
  }

  void _reset([String? message]) {
    _signalTimeout?.cancel();
    _bearingTimeout?.cancel();
    _session++;
    setState(() {
      _mode = null;
      _target = null;
      _guide = null;
      _signal = null;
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
      setState(
        () => _message = 'Enter the broadcasting phone’s six-digit code.',
      );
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
      await _channel.invokeMethod<void>(mode.name, {'code': _code.text});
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
    _bearingTimeout?.cancel();
    _pulses?.cancel();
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
    final close = metres != null && metres <= 5;
    final nearby = metres != null && metres <= 10;
    final accent = close ? const Color(0xFF57E3A2)
        : nearby ? const Color(0xFFFFB500) : const Color(0xFFB3D6FF);
    final distance = metres == null ? '—'
        : metres < 1 ? '< 1 m'
        : metres >= 100 ? '100+ m' : '~${metres.toStringAsFixed(1)} m';
    final aligned = (_turns - _turns.round()).abs() < 15 / 360;
    final hint = !_compassAvailable ? 'Compass sensor unavailable'
        : _canPoint ? (aligned ? 'Straight ahead' : _turns % 1 < 0.5 ? 'Turn right' : 'Turn left')
        : _target != null ? 'Too close for a reliable GPS direction'
        : _guide ?? 'Waiting for direction…';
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
                    padding: const EdgeInsets.symmetric(vertical: 22, horizontal: 12),
                    decoration: BoxDecoration(
                      color: close ? const Color(0xFF073C33)
                          : nearby ? const Color(0xFF432B0A) : const Color(0xFF071E3E),
                      borderRadius: BorderRadius.circular(28),
                    ),
                    child: Column(children: [
                      Text(broadcast ? 'YOUR CODE' : close ? 'VERY CLOSE'
                          : nearby ? 'NEARBY' : finding ? 'FINDING PHONE' : 'NEARBY FINDER',
                        style: TextStyle(color: accent, fontWeight: FontWeight.w700, letterSpacing: 2)),
                      const SizedBox(height: 16),
                      SizedBox.square(
                        dimension: 224,
                        child: Stack(alignment: Alignment.center, children: [
                          for (final size in [184.0, 130.0, 76.0])
                            Container(width: size, height: size,
                              decoration: BoxDecoration(shape: BoxShape.circle,
                                border: Border.all(color: accent.withValues(alpha: 0.35)))),
                          if (_canPoint) ...[
                            AnimatedRotation(
                              turns: _turns,
                              duration: const Duration(milliseconds: 180),
                              child: Stack(alignment: Alignment.center, children: [
                                SizedBox.square(dimension: 224,
                                  child: Align(alignment: Alignment.topCenter,
                                    child: AnimatedRotation(
                                      turns: -_turns,
                                      duration: const Duration(milliseconds: 180),
                                      child: _logo(accent),
                                    ))),
                                Icon(Icons.navigation_rounded, size: 55, color: accent),
                              ]),
                            ),
                          ] else
                            _logo(accent),
                        ]),
                      ),
                      const SizedBox(height: 8),
                      Text(broadcast ? _code.text : distance,
                        style: TextStyle(color: accent, fontSize: 40, fontWeight: FontWeight.bold)),
                      Text(broadcast ? 'Keep this screen open' : 'Estimated Bluetooth distance',
                        style: const TextStyle(color: Colors.white70)),
                      if (finding) ...[
                        const SizedBox(height: 16),
                        LinearProgressIndicator(
                          value: signal == null ? 0 : ((signal + 95) / 50).clamp(0.0, 1.0).toDouble(),
                          color: accent, backgroundColor: Colors.white12,
                          semanticsLabel: 'Bluetooth signal strength',
                        ),
                        const SizedBox(height: 16),
                        Text(signal == null ? 'Searching for the phone…' : hint,
                          textAlign: TextAlign.center, style: const TextStyle(color: Colors.white, fontSize: 17)),
                        if (_canPoint)
                          const Text('Approximate GPS direction · Hold flat',
                            textAlign: TextAlign.center, style: TextStyle(color: Colors.white70)),
                      ],
                    ]),
                  ),
                  if (broadcast)
                    Padding(padding: const EdgeInsets.only(top: 16),
                      child: Text(_guide ?? 'Enter this code on the paired finder phone. Approve Share here to send your live location.')),
                  if (finding)
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Vibrate within 5 m'),
                      value: !_muted,
                      onChanged: (enabled) {
                        setState(() => _muted = !enabled);
                        _syncPulses();
                      },
                    ),
                  if (_mode == null)
                    const Padding(padding: EdgeInsets.only(top: 16),
                      child: Text('For direction, pair both phones in Bluetooth settings and turn on Location. Only the broadcasting phone shares its position after approval.')),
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
                      child: const Text('Broadcast this phone'),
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
    width: 48, height: 48, padding: const EdgeInsets.all(3),
    decoration: BoxDecoration(color: Colors.white, shape: BoxShape.circle,
      border: Border.all(color: accent, width: 3)),
    child: ClipOval(child: Image.asset('assets/images/barkbeacon_icon.png',
      fit: BoxFit.contain, semanticLabel: _canPoint ? 'Direction of the other phone' : 'BarkBeacon')),
  );
}
