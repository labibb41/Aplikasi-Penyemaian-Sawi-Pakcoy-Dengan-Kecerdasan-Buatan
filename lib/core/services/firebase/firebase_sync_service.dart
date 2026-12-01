import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';

import '../../../models/plant_profile.dart';

/// Mengelola sinkronisasi profil tanaman, jadwal, status alat, dan alert
/// ke Cloud Firestore untuk inkubator aktif.
///
/// Jika Firebase belum dikonfigurasi (mis. `google-services.json` /
/// `firebase_options.dart` belum dipasang), service ini tetap aman dan
/// tidak menyebabkan crash (`isReady == false`).
class FirebaseSyncService {
  FirebaseSyncService._();
  static final FirebaseSyncService instance = FirebaseSyncService._();

  static const String defaultIncubatorId = 'inkubator_1';

  bool _initialized = false;
  bool get isReady => _initialized && Firebase.apps.isNotEmpty;

  FirebaseFirestore get _db => FirebaseFirestore.instance;

  DocumentReference<Map<String, dynamic>> get _incubatorDoc =>
      _db.collection('incubators').doc(defaultIncubatorId);

  CollectionReference<Map<String, dynamic>> get _plantsCol =>
      _incubatorDoc.collection('plants');

  CollectionReference<Map<String, dynamic>> get _alertsCol =>
      _incubatorDoc.collection('alerts');

  Future<bool> init({FirebaseOptions? options}) async {
    if (_initialized) return true;
    try {
      if (Firebase.apps.isEmpty) {
        if (options != null) {
          await Firebase.initializeApp(options: options);
        } else {
          await Firebase.initializeApp();
        }
      }
      _initialized = true;
      debugPrint('[Firebase] Terhubung ke Cloud Firestore');
      return true;
    } catch (e) {
      _initialized = false;
      debugPrint(
        '[Firebase] Belum dikonfigurasi, berjalan dengan penyimpanan lokal: $e',
      );
      return false;
    }
  }

  /// Mengambil semua profil tanaman & jadwal dari Firestore.
  Future<List<PlantProfile>> fetchPlants() async {
    if (!isReady) return const [];
    final snap = await _plantsCol.orderBy('updatedAt', descending: true).get();
    return snap.docs.map((doc) {
      final data = Map<String, dynamic>.from(doc.data());
      data['id'] ??= int.tryParse(doc.id);
      return PlantProfile.fromMap(data);
    }).toList();
  }

  /// Stream perubahan daftar tanaman secara real-time lintas perangkat.
  Stream<List<PlantProfile>> watchPlants() {
    if (!isReady) return const Stream.empty();
    return _plantsCol
        .orderBy('updatedAt', descending: true)
        .snapshots()
        .map((snap) {
      return snap.docs.map((doc) {
        final data = Map<String, dynamic>.from(doc.data());
        data['id'] ??= int.tryParse(doc.id);
        return PlantProfile.fromMap(data);
      }).toList();
    });
  }

  /// Menyimpan atau memperbarui profil tanaman & jadwal ke Firestore.
  Future<void> upsertPlant(PlantProfile plant) async {
    if (!isReady) return;
    final data = plant.toMap();
    data['tglMulai'] = Timestamp.fromDate(plant.tglMulai);
    data['updatedAt'] = FieldValue.serverTimestamp();

    final docRef = _plantsCol.doc(plant.id.toString());
    final existing = await docRef.get();
    if (!existing.exists) {
      data['createdAt'] = FieldValue.serverTimestamp();
    }
    await docRef.set(data, SetOptions(merge: true));
  }

  /// Menghapus profil tanaman dari Firestore.
  Future<void> deletePlant(int plantId) async {
    if (!isReady) return;
    await _plantsCol.doc(plantId.toString()).delete();
  }

  /// Menyimpan ID tanaman aktif ke dokumen inkubator.
  Future<void> setActivePlantId(int? plantId) async {
    if (!isReady) return;
    await _incubatorDoc.set({
      'activePlantId': plantId?.toString(),
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  /// Mengambil ID tanaman aktif dari dokumen inkubator.
  Future<int?> fetchActivePlantId() async {
    if (!isReady) return null;
    final doc = await _incubatorDoc.get();
    final raw = doc.data()?['activePlantId'];
    if (raw == null) return null;
    return int.tryParse(raw.toString());
  }

  /// Menyimpan mode kontrol (`auto` / `manual`) ke dokumen inkubator.
  Future<void> setMode(String mode) async {
    if (!isReady) return;
    await _incubatorDoc.set({
      'mode': mode.toLowerCase(),
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  /// Mencatat alert/notifikasi penting ke sub-koleksi `alerts`.
  Future<void> saveAlert({
    required String type,
    required String title,
    required String body,
  }) async {
    if (!isReady) return;
    await _alertsCol.add({
      'type': type,
      'title': title,
      'body': body,
      'isRead': false,
      'createdAt': FieldValue.serverTimestamp(),
    });
  }

  /// Stream hasil deteksi etiolasi Sisi Atas terbaru (auto-capture Raspi terjadwal).
  Stream<Map<String, dynamic>?> watchLatestTopEtiolasi() {
    if (!isReady) return const Stream.empty();
    return _incubatorDoc
        .collection('etiolasi_latest')
        .doc('top')
        .snapshots()
        .map((doc) => doc.data());
  }
}
