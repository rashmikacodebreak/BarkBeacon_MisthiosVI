import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:geolocator/geolocator.dart';
import 'package:url_launcher/url_launcher.dart';

import 'dart:ui' as ui;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

CollectionReference<Map<String, dynamic>> get _reports =>
    FirebaseFirestore.instance.collection('missingReports');

Future<User> _signedInUser() async {
  final auth = FirebaseAuth.instance;
  final user =
      await auth.authStateChanges().first ??
      (await auth.signInAnonymously()).user;
  if (user == null) throw StateError('Could not sign in.');
  return user;
}

class MissingPetsPage extends StatefulWidget {
  const MissingPetsPage({super.key, this.activeName = ''});
  final String activeName;

  @override
  State<MissingPetsPage> createState() => _MissingPetsPageState();
}

class _MissingPetsPageState extends State<MissingPetsPage> {
  late Future<User> session;
  late Stream<QuerySnapshot<Map<String, dynamic>>> reports;

  @override
  void initState() {
    super.initState();
    connect();
  }

  void connect() {
    session = _signedInUser();
    reports = _reports.orderBy('createdAt', descending: true).snapshots();
  }

  Future<void> found(
    DocumentReference<Map<String, dynamic>> report,
    String name,
  ) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('Found $name?'),
        content: const Text(
          'Remove this missing report for everyone? Your saved pet stays in My Pets.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Remove report'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await report.delete();
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Could not remove report. Check your connection and owner permissions.',
            ),
          ),
        );
    }
  }

  Future<void> openForm({String? reportId, String? petName}) async {
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => _ReportForm(
          reportId: reportId,
          petName: petName ?? widget.activeName,
        ),
      ),
    );
    if (!mounted || saved != true) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          reportId == null ? 'Missing pet reported.' : 'Sighting submitted.',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<User>(
      future: session,
      builder: (context, auth) {
        if (auth.hasError) {
          return Center(
            child: TextButton(
              onPressed: () => setState(connect),
              child: const Text('Could not sign in. Retry'),
            ),
          );
        }
        if (!auth.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.all(20),
              child: FilledButton.icon(
                onPressed: () => openForm(),
                icon: const Icon(Icons.add),
                label: const Text('Report a missing pet'),
              ),
            ),
            Expanded(
              child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                stream: reports,
                builder: (context, snapshot) {
                  if (snapshot.hasError) {
                    return Center(
                      child: TextButton(
                        onPressed: () => setState(connect),
                        child: const Text('Could not load reports. Retry'),
                      ),
                    );
                  }
                  if (!snapshot.hasData) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  final docs = snapshot.data!.docs;
                  if (docs.isEmpty) {
                    return const Center(
                      child: Text('No missing pets reported yet.'),
                    );
                  }
                  return ListView.builder(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    itemCount: docs.length,
                    itemBuilder: (context, index) {
                      final report = docs[index];
                      final data = report.data();
                      final petName = data['petName'] as String;
                      final photo = data['photo'] as Blob;
                      return Card(
                        key: ValueKey(report.id),
                        clipBehavior: Clip.antiAlias,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Image.memory(
                              photo.bytes,
                              height: 180,
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) => const SizedBox(
                                height: 100,
                                child: Icon(Icons.broken_image_outlined),
                              ),
                            ),
                            ListTile(
                              title: Text(petName),
                              subtitle: Text(
                                "Last seen near ${data['location']}\n${data['description']}",
                              ),
                            ),
                            if (data['ownerId'] == auth.data!.uid) ...[
                              ExpansionTile(
                                title: const Text('View sightings'),
                                children: [
                                  _SightingsList(report: report.reference),
                                ],
                              ),
                              OutlinedButton.icon(
                                onPressed: () =>
                                    found(report.reference, petName),
                                icon: const Icon(Icons.check_circle_outline),
                                label: const Text('Found dog'),
                              ),
                            ] else
                              TextButton(
                                onPressed: () => openForm(
                                  reportId: report.id,
                                  petName: petName,
                                ),
                                child: const Text('Submit a sighting'),
                              ),
                          ],
                        ),
                      );
                    },
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }
}

class _SightingsList extends StatefulWidget {
  const _SightingsList({required this.report});

  final DocumentReference<Map<String, dynamic>> report;

  @override
  State<_SightingsList> createState() => _SightingsListState();
}

class _SightingsListState extends State<_SightingsList> {
  late final sightings = widget.report
      .collection('sightings')
      .orderBy('createdAt', descending: true)
      .snapshots();

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: sightings,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return const ListTile(title: Text('Could not load sightings.'));
        }
        if (!snapshot.hasData) return const LinearProgressIndicator();
        final docs = snapshot.data!.docs;
        if (docs.isEmpty) {
          return const ListTile(title: Text('No sightings yet.'));
        }
        return Column(
          children: [for (final doc in docs) sightingTile(context, doc.data())],
        );
      },
    );
  }
}

class _ReportForm extends StatefulWidget {
  const _ReportForm({this.reportId, this.petName});

  final String? reportId;
  final String? petName;

  @override
  State<_ReportForm> createState() => _ReportFormState();
}

class _ReportFormState extends State<_ReportForm> {
  final form = GlobalKey<FormState>();
  late final name = TextEditingController(
    text: isSighting ? '' : widget.petName,
  );
  final map = MapController();
  LatLng? pin;

  Future<void> locate() async {
    final previous = pin;
    try {
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied)
        permission = await Geolocator.requestPermission();
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever)
        throw StateError('No permission');
      final pos = await Geolocator.getCurrentPosition().timeout(
        const Duration(seconds: 12),
      );
      if (!mounted || previous != pin || busy) return;
      final point = LatLng(pos.latitude, pos.longitude);
      map.move(point, 18);
      setState(() => pin = point);
    } catch (_) {
      if (mounted)
        setState(
          () => error = 'Location unavailable. Tap the map to place your pin.',
        );
    }
  }

  final location = TextEditingController();
  final description = TextEditingController();
  final picker = ImagePicker();
  Blob? photo;
  String? error;
  bool busy = false;

  bool get isSighting => widget.reportId != null;

  @override
  void dispose() {
    map.dispose();
    name.dispose();
    location.dispose();
    description.dispose();
    super.dispose();
  }

  Future<void> pickPhoto() async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final file = await picker.pickImage(
        source: ImageSource.gallery,
        maxWidth: 1000,
        maxHeight: 1000,
        imageQuality: 70,
        requestFullMetadata: false,
      );
      if (file == null || !mounted) return;
      if (await file.length() > 500000) {
        if (mounted) setState(() => error = 'Choose a photo under 500 KB.');
        return;
      }
      final bytes = await file.readAsBytes();
      final codec = await ui.instantiateImageCodec(bytes);
      codec.dispose();
      if (mounted) setState(() => photo = Blob(bytes));
    } catch (_) {
      if (mounted) {
        setState(() => error = 'Could not open that photo. Try another one.');
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> save() async {
    if (busy || !form.currentState!.validate()) return;
    if (isSighting && pin == null) {
      setState(() => error = 'Tap the map to drop a pin.');
      return;
    }
    if (!isSighting && photo == null) {
      setState(() => error = 'Choose a photo of your pet.');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      busy = true;
      error = null;
    });
    final fields = <String, dynamic>{
      'location': isSighting ? coordinates(pin!) : location.text.trim(),
      'description': isSighting && description.text.trim().isEmpty
          ? 'Spotted here'
          : description.text.trim(),
      'createdAt': FieldValue.serverTimestamp(),
    };
    try {
      final user = await _signedInUser();
      final reportId = widget.reportId;
      if (reportId == null) {
        await _reports.add({
          ...fields,
          'ownerId': user.uid,
          'petName': name.text.trim(),
          'photo': photo!,
        });
      } else {
        await _reports.doc(reportId).collection('sightings').add({
          ...fields,
          'reporterId': user.uid,
        });
      }
      if (mounted) Navigator.of(context).pop(true);
    } on FirebaseException catch (failure) {
      if (mounted) {
        setState(
          () => error = failure.code == 'permission-denied'
              ? 'You don’t have permission to submit this report.'
              : 'Could not submit. Check your connection and try again.',
        );
      }
    } catch (_) {
      if (mounted) {
        setState(() => error = 'Could not submit. Please try again.');
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Widget field(
    TextEditingController controller,
    String label,
    int limit, {
    int lines = 1,
  }) {
    return TextFormField(
      controller: controller,
      decoration: InputDecoration(labelText: label),
      enabled: !busy,
      maxLength: limit,
      maxLines: lines,
      validator: isSighting
          ? null
          : (value) => (value ?? '').trim().isEmpty ? 'Required' : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(isSighting ? 'Submit a sighting' : 'Report a missing pet'),
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 600),
          child: Form(
            key: form,
            child: ListView(
              padding: const EdgeInsets.all(20),
              children: [
                if (isSighting) ...[
                  Text(
                    'Where did you see ${widget.petName}?',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const Text('Tap to place or move the pin. Pinch to zoom.'),
                  const SizedBox(height: 12),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    child: SizedBox(
                      height: MediaQuery.sizeOf(context).height * .43,
                      child: FlutterMap(
                        mapController: map,
                        options: MapOptions(
                          initialCenter: const LatLng(6.9271, 79.8612),
                          initialZoom: 13,
                          maxZoom: 19,
                          onTap: (_, point) {
                            if (!busy)
                              setState(() {
                                pin = point;
                                error = null;
                              });
                          },
                        ),
                        children: [
                          TileLayer(
                            urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                            userAgentPackageName: 'com.example.bark_beacon',
                            maxNativeZoom: 19,
                          ),
                          if (pin != null)
                            MarkerLayer(
                              markers: [
                                Marker(
                                  point: pin!,
                                  alignment: Alignment.topCenter,
                                  width: 48,
                                  height: 48,
                                  child: const Icon(
                                    Icons.location_pin,
                                    size: 48,
                                    color: Color(0xFFC43300),
                                  ),
                                ),
                              ],
                            ),
                          RichAttributionWidget(
                            attributions: [
                              TextSourceAttribution(
                                'OpenStreetMap contributors',
                                onTap: () => launchUrl(
                                  Uri.https(
                                    'www.openstreetmap.org',
                                    '/copyright',
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: busy ? null : locate,
                    icon: const Icon(Icons.my_location),
                    label: const Text('Use my location'),
                  ),
                  if (pin != null) Center(child: Text(coordinates(pin!))),
                  const SizedBox(height: 12),
                ] else
                  field(name, 'Pet name', 80),
                if (!isSighting) field(location, 'Last-seen location', 200),
                field(
                  description,
                  isSighting ? 'Notes (optional)' : 'Pet description',
                  1000,
                  lines: isSighting ? 2 : 4,
                ),
                if (!isSighting) ...[
                  if (photo != null) Image.memory(photo!.bytes, height: 160),
                  OutlinedButton.icon(
                    onPressed: busy ? null : pickPhoto,
                    icon: const Icon(Icons.photo_library_outlined),
                    label: Text(
                      photo == null ? 'Choose pet photo' : 'Change photo',
                    ),
                  ),
                ],
                if (error != null)
                  Text(
                    error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                const SizedBox(height: 12),
                FilledButton(
                  onPressed: busy ? null : save,
                  child: Text(isSighting ? 'Submit sighting' : 'Submit'),
                ),
                if (busy) const LinearProgressIndicator(),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

String coordinates(LatLng p) =>
    '${p.latitude.toStringAsFixed(6)}, ${p.longitude.toStringAsFixed(6)}';

Widget sightingTile(BuildContext context, Map<String, dynamic> data) {
  final location = data['location'] as String;
  final parts = location.split(',');
  final lat = double.tryParse(parts.first);
  final lng = double.tryParse(parts.last);
  final valid =
      parts.length == 2 &&
      lat != null &&
      lng != null &&
      lat.abs() <= 90 &&
      lng.abs() <= 180;
  return ListTile(
    title: Text(location),
    subtitle: Text(data['description'] as String),
    trailing: valid ? const Icon(Icons.map_outlined) : null,
    onTap: !valid
        ? null
        : () async {
            final pair = '$lat,$lng';
            for (final url in [
              'geo:$pair?q=$pair',
              'https://www.google.com/maps/search/?api=1&query=$pair',
            ]) {
              try {
                if (await launchUrl(
                  Uri.parse(url),
                  mode: LaunchMode.externalApplication,
                ))
                  return;
              } catch (_) {}
            }
            if (context.mounted)
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('Unable to open a map app.')),
              );
          },
  );
}
