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
  double _dialTurns = 0;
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
        final delta = (next - (_heading ?? 0) + 540) % 360 - 180;
        setState(() {
          _heading = next;
          _dialTurns -= delta / 360;
        });
      case 'rssi':
        if (_mode != _Mode.find) return;
        final sample = (event.arguments as num).toDouble();
        if (sample >= 0 || sample < -120) return;
        setState(() {
          _signal = _signal == null ? sample : _signal! * 0.8 + sample * 0.2;
          _message = null;
        });
        _signalTimeout?.cancel();
        _signalTimeout = Timer(const Duration(seconds: 5), () {
          setState(() {
            _signal = null;
            _message = 'Signal lost. Move closer to the broadcasting phone.';
          });
        });
      case 'radioStopped':
        _reset(event.arguments as String);
    }
  }

  void _reset([String? message]) {
    _signalTimeout?.cancel();
    _session++;
    setState(() {
      _mode = null;
      _signal = null;
      _message = message;
      _busy = false;
    });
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
    final metres = signal == null
        ? null
        : math.pow(10, (-59 - signal) / 24).clamp(0.2, 100).toDouble();
    final distance = metres == null
        ? '—'
        : metres < 1
        ? 'Under 1 m'
        : metres >= 100
        ? '100+ m'
        : '~${metres.round()} m';
    final heading = _heading;
    final bearing = heading == null ? '—' : '${heading.round() % 360}°';

    return Scaffold(
      appBar: AppBar(title: const Text('Nearby Finder')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: ListView(
              padding: const EdgeInsets.all(24),
              children: [
                if (!_supported)
                  const Text('Nearby Finder is available on Android.')
                else ...[
                  Center(
                    child: Container(
                      width: 190,
                      height: 190,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: theme.colorScheme.primaryContainer,
                        border: Border.all(
                          color: theme.colorScheme.outlineVariant,
                        ),
                      ),
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          if (heading != null)
                            AnimatedRotation(
                              turns: _dialTurns,
                              duration: const Duration(milliseconds: 120),
                              child: Column(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  const Padding(
                                    padding: EdgeInsets.only(top: 12),
                                    child: Text('N'),
                                  ),
                                  Icon(
                                    Icons.navigation,
                                    size: 64,
                                    color: theme.colorScheme.primary,
                                  ),
                                  const Padding(
                                    padding: EdgeInsets.only(bottom: 12),
                                    child: Text('S'),
                                  ),
                                ],
                              ),
                            )
                          else
                            const Icon(Icons.explore_outlined, size: 56),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    !_compassAvailable
                        ? 'Compass sensor unavailable'
                        : 'Magnetic heading · $bearing',
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 24),
                  if (_mode == _Mode.broadcast) ...[
                    Text(
                      _code.text,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.displaySmall,
                    ),
                    const Text(
                      'Enter this code on the finder phone. Keep this screen open.',
                      textAlign: TextAlign.center,
                    ),
                  ] else ...[
                    Text(
                      distance,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.displaySmall,
                    ),
                    const Text(
                      'Estimated Bluetooth distance',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 12),
                    LinearProgressIndicator(
                      value: signal == null
                          ? 0
                          : ((signal + 95) / 50).clamp(0.0, 1.0).toDouble(),
                      semanticsLabel: 'Bluetooth signal strength',
                    ),
                    if (_mode == _Mode.find &&
                        signal == null &&
                        _message == null)
                      const Padding(
                        padding: EdgeInsets.only(top: 12),
                        child: Text('Looking for the broadcasting phone…'),
                      ),
                  ],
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
}
