import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/constants/app_colors.dart';
import '../../../core/services/firebase/firebase_sync_service.dart';
import '../../../core/services/mqtt/mqtt_service.dart';
import '../../../core/utils/server_url_utils.dart';
import '../../../core/utils/snackbar_utils.dart';
import '../widgets/in_app_camera_screen.dart';

class EtiolasiTab extends StatefulWidget {
  const EtiolasiTab({super.key});

  @override
  State<EtiolasiTab> createState() => _EtiolasiTabState();
}

class _EtiolasiTabState extends State<EtiolasiTab> {
  final ImagePicker _picker = ImagePicker();

  // ── Konfigurasi Server AI ──────────────────────────────────────────────────
  // _serverBaseUrl menyimpan URL lengkap, contoh:
  //   - http://192.168.100.9:8000  (jaringan lokal)
  //   - https://abc.trycloudflare.com  (via Cloudflare Tunnel)
  String _serverBaseUrl = kIsWeb
      ? 'http://localhost:8000'
      : normalizeServerUrl('192.168.100.9');

  String _raspiCaptureUrl = 'auto';

  bool _isDiscoveringServer = false;
  bool _isServerOnline = false;

  StreamSubscription<String>? _serverUrlSub;
  StreamSubscription<Map<String, dynamic>?>? _firestoreTopSub;
  String? _lastFirestoreCapturedAt;

  // Sisi Atas (Top View)
  XFile? _topImage;
  bool _isCapturingTopRaspi = false;
  bool _isAnalyzingTop = false;
  Map<String, String>? _topResult;
  String? _topAnnotatedImageBase64;
  bool _showTopAnnotated = true; // Toggle Foto Asli vs Hasil Deteksi

  // Sisi Samping (Side View)
  XFile? _sideImage;
  bool _isCapturingSideRaspi = false;
  bool _isAnalyzingSide = false;
  Map<String, String>? _sideResult;
  String? _sideAnnotatedImageBase64;
  bool _showSideAnnotated = true;

  @override
  void initState() {
    super.initState();
    _initServerConnection();
    _retrieveLostCameraImage();
  }

  /// Pulihkan hasil kamera jika Android sempat menutup Activity saat kamera dibuka.
  Future<void> _retrieveLostCameraImage() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      final response = await _picker.retrieveLostData();
      if (response.isEmpty || response.file == null) return;

      final prefs = await SharedPreferences.getInstance();
      final isTop = prefs.getBool('pending_camera_is_top') ?? true;
      await prefs.remove('pending_camera_is_top');

      if (!mounted) return;
      setState(() {
        if (isTop) {
          _topImage = response.file;
          _topResult = null;
          _topAnnotatedImageBase64 = null;
          _showTopAnnotated = true;
        } else {
          _sideImage = response.file;
          _sideResult = null;
        }
      });
    } catch (e) {
      debugPrint('[Etiolasi] retrieveLostData error: $e');
    }
  }

  Future<void> _initServerConnection() async {
    await _loadSavedServerUrl();
    _listenMqttServerUrl();
    _listenFirestoreTopEtiolasi();
    // Jika MQTT sudah menerima URL sebelum tab ini dibuka, pakai langsung
    final mqttUrl = MqttService.instance.latestServerUrl;
    if (mqttUrl != null && mqttUrl.isNotEmpty) {
      final normalized = normalizeServerUrl(mqttUrl);
      if (mounted) {
        setState(() => _serverBaseUrl = normalized);
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('semaiku_server_url', normalized);
    }
    // Otomatis cari/cek server begitu menu dibuka!
    await _autoDiscoverServer();
  }

  @override
  void dispose() {
    _serverUrlSub?.cancel();
    _firestoreTopSub?.cancel();
    super.dispose();
  }

  /// Dengarkan hasil auto-capture Sisi Atas terjadwal (08:00, 12:00, 15:00) dari Firestore.
  void _listenFirestoreTopEtiolasi() {
    _firestoreTopSub?.cancel();
    _firestoreTopSub = FirebaseSyncService.instance
        .watchLatestTopEtiolasi()
        .listen((data) async {
      if (!mounted || data == null) return;
      final capturedAt = data['captured_at']?.toString();
      if (capturedAt == null || capturedAt == _lastFirestoreCapturedAt) return;

      // Abaikan snapshot awal dari Firestore agar foto lama (hari/jadwal sebelumnya)
      // tidak langsung muncul menempel saat baru membuka aplikasi.
      final isInitialSnapshot = _lastFirestoreCapturedAt == null;
      _lastFirestoreCapturedAt = capturedAt;
      if (isInitialSnapshot) return;

      final annotatedB64 = data['annotated_image'] as String?;
      XFile? previewFile = _topImage;
      if (annotatedB64 != null && annotatedB64.isNotEmpty) {
        try {
          final clean = annotatedB64.replaceFirst(
            RegExp(r'data:image\/[a-z]+;base64,'),
            '',
          );
          final bytes = base64Decode(clean);
          if (kIsWeb) {
            previewFile = XFile.fromData(
              bytes,
              name: 'raspi_scheduled_top.jpg',
              mimeType: 'image/jpeg',
            );
          } else {
            final f = File(
              '${Directory.systemTemp.path}/raspi_sched_top_${DateTime.now().millisecondsSinceEpoch}.jpg',
            );
            await f.writeAsBytes(bytes, flush: true);
            previewFile = XFile(f.path);
          }
        } catch (e) {
          debugPrint('[Etiolasi] Gagal decode gambar Firestore: $e');
        }
      }

      if (!mounted || previewFile == null) return;
      final totalKotak = (data['total_kotak'] ?? 0) as num;
      final bijiDeteksi = (data['biji_terdeteksi'] ?? 0) as num;
      final kotakKosong = data['kotak_kosong'] ?? 0;
      final dayaKecambah = data['daya_kecambah'] ?? 100.0;
      final slot = data['schedule_slot']?.toString();
      String waktuLabel = '';
      final parsedCap = DateTime.tryParse(capturedAt);
      if (parsedCap != null) {
        final d = parsedCap.day.toString().padLeft(2, '0');
        final m = parsedCap.month.toString().padLeft(2, '0');
        final hh = parsedCap.hour.toString().padLeft(2, '0');
        final mm = parsedCap.minute.toString().padLeft(2, '0');
        waktuLabel = ' • $d/$m $hh:$mm';
      }

      setState(() {
        _topImage = previewFile;
        _topAnnotatedImageBase64 = annotatedB64;
        _showTopAnnotated = true;
        _topResult = {
          'status': data['status_keseluruhan']?.toString() ?? 'Normal',
          'tipe_foto': slot != null
              ? '${data['framing_type'] ?? 'Fleksibel'} (Jadwal $slot$waktuLabel)'
              : '${data['framing_type'] ?? 'Fleksibel'}$waktuLabel',
          'total_kotak': '$totalKotak Lubang',
          'biji_terdeteksi': '$bijiDeteksi Biji ($dayaKecambah%)',
          'kotak_kosong': '$kotakKosong Lubang',
          'bibit_normal':
              '${data['normal'] ?? 0} Bibit (${data['persentase_normal'] ?? 0}%)',
          'etiolasi_ringan': '${data['etiolasi_ringan'] ?? 0} Bibit',
          'etiolasi_berat': '${data['etiolasi_berat'] ?? 0} Bibit',
          'catatan': data['rekomendasi']?.toString() ?? '',
        };
      });
    });
  }

  /// Muat URL server & URL kamera Raspi yang sudah disimpan sebelumnya.
  Future<void> _loadSavedServerUrl() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString('semaiku_server_url');
    final savedRaspi = prefs.getString('semaiku_raspi_capture_url');
    if (!mounted) return;
    setState(() {
      if (saved != null && saved.isNotEmpty) {
        _serverBaseUrl = saved;
      }
      if (savedRaspi != null && savedRaspi.isNotEmpty) {
        _raspiCaptureUrl = savedRaspi;
      }
    });
  }

  /// Subscribe ke stream URL server dari MQTT (dikirim oleh start_all.py via Cloudflare Tunnel).
  void _listenMqttServerUrl() {
    _serverUrlSub = MqttService.instance.serverUrlStream.listen((url) async {
      if (!mounted) return;
      final normalized = normalizeServerUrl(url);
      // Simpan ke preferences
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('semaiku_server_url', normalized);

      setState(() {
        _serverBaseUrl = normalized;
        _isServerOnline = false; // reset, akan dicek ulang
      });

      if (mounted) {
        showAppSnackBar(
          context,
          '🌐 URL server AI diperbarui via MQTT: $normalized',
          icon: Icons.cloud_done_rounded,
          iconColor: const Color(0xFF4ADE80),
        );
      }

      // Langsung cek koneksi ke URL baru
      final ok = await _pingServer(normalized);
      if (mounted) setState(() => _isServerOnline = ok);
    });
  }

  /// Memindai jaringan secara otomatis untuk menemukan server tanpa perlu input manual.
  /// Mendukung URL lokal (IP) maupun Cloudflare Tunnel.
  Future<void> _autoDiscoverServer({bool showFeedback = false}) async {
    if (_isDiscoveringServer) return;
    setState(() => _isDiscoveringServer = true);

    String? foundUrl;

    // Tahap 1: Cek URL yang sudah tersimpan (termasuk URL Cloudflare Tunnel via MQTT)
    final candidateUrls = <String>{
      _serverBaseUrl,
      if (kIsWeb) ...[
        if (Uri.base.host.isNotEmpty) normalizeServerUrl(Uri.base.host),
        'http://localhost:8000',
        'http://127.0.0.1:8000',
      ],
      normalizeServerUrl('192.168.100.9'),
      normalizeServerUrl('192.168.1.100'),
    };

    for (final testUrl in candidateUrls) {
      if (await _pingServer(testUrl)) {
        foundUrl = testUrl;
        break;
      }
    }

    // Tahap 2: UDP Broadcast untuk discovery di jaringan lokal (Khusus HP / Android)
    if (foundUrl == null && !kIsWeb) {
      final foundIp = await _udpDiscover();
      if (foundIp != null) foundUrl = normalizeServerUrl(foundIp);
    }

    // Tahap 3: Pemindaian Subnet Lokal Cepat (Fallback jika router blokir broadcast)
    if (foundUrl == null && !kIsWeb) {
      final foundIp = await _fastSubnetScan();
      if (foundIp != null) foundUrl = normalizeServerUrl(foundIp);
    }

    if (!mounted) return;

    if (foundUrl != null) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('semaiku_server_url', foundUrl);
      setState(() {
        _serverBaseUrl = foundUrl!;
        _isServerOnline = true;
        _isDiscoveringServer = false;
      });
      if (showFeedback && mounted) {
        showAppSnackBar(
          context,
          '✅ Server AI terdeteksi otomatis: $_serverBaseUrl',
        );
      }
    } else {
      setState(() {
        _isServerOnline = false;
        _isDiscoveringServer = false;
      });
      if (showFeedback && mounted) {
        showAppSnackBar(
          context,
          '⚠️ Laptop belum terdeteksi. Pastikan file jalankan_server.bat aktif di laptop.',
        );
      }
    }
  }

  /// Cek respons server melalui HTTP GET /api/health.
  /// Menerima URL lengkap (http://IP:8000 atau https://xxx.trycloudflare.com).
  Future<bool> _pingServer(String urlOrIp) async {
    try {
      final baseUrl = normalizeServerUrl(urlOrIp);
      // Cloudflare Tunnel memerlukan header User-Agent yang valid (non-empty)
      // agar tidak mendapatkan "challenge" response (403/503).
      final res = await http
          .get(
            Uri.parse('$baseUrl/api/health'),
            headers: {
              'User-Agent': 'SemaiKuApp/1.0',
              'Accept': 'application/json',
              'ngrok-skip-browser-warning': 'true',
            },
          )
          .timeout(
            // Cloudflare Tunnel cold-start bisa 5–8 detik, beri toleransi lebih
            baseUrl.startsWith('https://')
                ? const Duration(seconds: 10)
                : const Duration(milliseconds: 2500),
          );
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Deteksi cepat lewat UDP Broadcast pada port 8888
  Future<String?> _udpDiscover() async {
    try {
      final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket.broadcastEnabled = true;

      final data = utf8.encode('SEMAIKU_DISCOVER');
      socket.send(data, InternetAddress('255.255.255.255'), 8888);

      final completer = Completer<String?>();
      late StreamSubscription sub;

      sub = socket.listen((event) {
        if (event == RawSocketEvent.read) {
          final datagram = socket.receive();
          if (datagram != null) {
            final reply = utf8.decode(datagram.data);
            if (reply.startsWith('SEMAIKU_OFFER')) {
              if (!completer.isCompleted) {
                completer.complete(datagram.address.address);
              }
            }
          }
        }
      });

      final result = await completer.future.timeout(
        const Duration(milliseconds: 1200),
        onTimeout: () => null,
      );

      await sub.cancel();
      socket.close();
      return result;
    } catch (_) {
      return null;
    }
  }

  /// Memindai host-host subnet lokal secara paralel
  Future<String?> _fastSubnetScan() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLinkLocal: false,
      );

      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          final myIp = addr.address;
          if (myIp == '127.0.0.1') continue;

          final parts = myIp.split('.');
          if (parts.length != 4) continue;
          final prefix = '${parts[0]}.${parts[1]}.${parts[2]}';
          final myHost = int.tryParse(parts[3]) ?? 100;

          // Targetkan gateway dan host terdekat di sekitar HP
          final targetHosts = <int>{};
          targetHosts.addAll([
            1,
            2,
            3,
            4,
            5,
            10,
            15,
            20,
            50,
            100,
            101,
            102,
            103,
            104,
          ]);
          for (int i = myHost - 6; i <= myHost + 6; i++) {
            if (i > 0 && i < 255) targetHosts.add(i);
          }

          final futures = targetHosts.map((h) async {
            final testIp = '$prefix.$h';
            final isUp = await _pingServer(normalizeServerUrl(testIp));
            return isUp ? testIp : null;
          });

          final results = await Future.wait(futures);
          for (final res in results) {
            if (res != null) return res;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  Future<void> _pickImage({
    required bool isTop,
    required ImageSource source,
  }) async {
    try {
      XFile? picked;
      if (source == ImageSource.camera && !kIsWeb) {
        picked = await Navigator.of(context).push<XFile>(
          MaterialPageRoute(
            builder: (_) => InAppCameraScreen(
              title: isTop
                  ? 'Kamera Sisi Atas (Top View)'
                  : 'Kamera Sisi Samping (Side View)',
            ),
          ),
        );
      } else {
        picked = await _picker.pickImage(
          source: source,
          maxWidth: 1280,
          maxHeight: 1280,
          imageQuality: 88,
        );
      }

      if (picked != null) {
        setState(() {
          if (isTop) {
            _topImage = picked;
            _topResult = null; // reset hasil lama saat ganti foto
            _topAnnotatedImageBase64 = null;
            _showTopAnnotated = true;
          } else {
            _sideImage = picked;
            _sideResult = null;
          }
        });

        if (mounted) {
          showAppSnackBar(
            context,
            'Foto ${isTop ? "Sisi Atas" : "Sisi Samping"} berhasil diambil, memproses analisis...',
          );
          unawaited(isTop ? _analyzeTop() : _analyzeSide());
        }
      }
    } catch (e) {
      if (mounted) {
        showAppSnackBar(context, 'Gagal mengambil gambar: $e');
      }
    }
  }

  /// Mengambil citra JPEG terbaru dari Raspberry Pi Capture Node (via Server AI atau langsung).
  Future<void> _captureFromRaspi({required bool isTop}) async {
    if ((isTop && _isCapturingTopRaspi) || (!isTop && _isCapturingSideRaspi)) {
      return;
    }

    setState(() {
      if (isTop) {
        _isCapturingTopRaspi = true;
      } else {
        _isCapturingSideRaspi = true;
      }
    });

    try {
      if (!_isServerOnline) {
        await _autoDiscoverServer();
      }

      final raspiTarget = _raspiCaptureUrl.trim();
      final ts = DateTime.now().millisecondsSinceEpoch;
      final Uri captureUri = _isServerOnline
          ? Uri.parse(
              '$_serverBaseUrl/api/raspi/capture?raspi_url=${Uri.encodeComponent(raspiTarget)}&_t=$ts',
            )
          : Uri.parse(
              raspiTarget.contains('?') ? '$raspiTarget&_t=$ts' : '$raspiTarget?_t=$ts',
            );

      final response = await http
          .get(
            captureUri,
            headers: const {
              'User-Agent': 'SemaiKuApp/1.0',
              'ngrok-skip-browser-warning': 'true',
              'Cache-Control': 'no-cache',
            },
          )
          .timeout(const Duration(seconds: 15));

      if (response.statusCode != 200 || response.bodyBytes.isEmpty) {
        throw Exception('HTTP ${response.statusCode}');
      }

      final XFile picked;
      if (kIsWeb) {
        picked = XFile.fromData(
          response.bodyBytes,
          name: 'raspi_${isTop ? 'top' : 'side'}.jpg',
          mimeType: 'image/jpeg',
        );
      } else {
        final tempFile = File(
          '${Directory.systemTemp.path}/raspi_${isTop ? 'top' : 'side'}_${DateTime.now().millisecondsSinceEpoch}.jpg',
        );
        await tempFile.writeAsBytes(response.bodyBytes, flush: true);
        picked = XFile(tempFile.path);
      }

      if (!mounted) return;
      setState(() {
        if (isTop) {
          _topImage = picked;
          _topResult = null;
          _topAnnotatedImageBase64 = null;
          _showTopAnnotated = true;
        } else {
          _sideImage = picked;
          _sideResult = null;
          _sideAnnotatedImageBase64 = null;
          _showSideAnnotated = true;
        }
      });

      showAppSnackBar(
        context,
        'Foto ${isTop ? "Sisi Atas" : "Sisi Samping"} diambil dari Raspi, memproses analisis...',
      );
      unawaited(isTop ? _analyzeTop() : _analyzeSide());
    } catch (e) {
      if (mounted) {
        showAppSnackBar(
          context,
          'Gagal mengambil foto dari Kamera Raspi: $e',
          icon: Icons.videocam_off_rounded,
          iconColor: const Color(0xFFF87171),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          if (isTop) {
            _isCapturingTopRaspi = false;
          } else {
            _isCapturingSideRaspi = false;
          }
        });
      }
    }
  }

  void _showServerConfigDialog() {
    final ctrl = TextEditingController(text: displayServerInput(_serverBaseUrl));
    final raspiCtrl = TextEditingController(text: _raspiCaptureUrl);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Row(
          children: [
            Icon(Icons.laptop_chromebook_rounded, color: AppColors.primary),
            SizedBox(width: 8),
            Text(
              'Pengaturan Server AI',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Aplikasi mendeteksi server secara otomatis (via MQTT atau jaringan lokal). Anda juga bisa memasukkan alamat server secara manual:',
              style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              decoration: InputDecoration(
                hintText: '192.168.100.9 atau https://xxx.trycloudflare.com',
                hintStyle: const TextStyle(fontSize: 11, color: AppColors.textSecondary),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
              ),
              keyboardType: TextInputType.url,
            ),
            const SizedBox(height: 12),
            const Text(
              'URL Kamera Raspberry Pi (Capture Node):',
              style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
            ),
            const SizedBox(height: 6),
            TextField(
              controller: raspiCtrl,
              decoration: InputDecoration(
                hintText: 'auto (via MQTT) atau http://10.34.204.168:5000/capture',
                hintStyle: const TextStyle(fontSize: 11, color: AppColors.textSecondary),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
              ),
              keyboardType: TextInputType.url,
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                OutlinedButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    _autoDiscoverServer(showFeedback: true);
                  },
                  icon: const Icon(Icons.radar_rounded, size: 16),
                  label: const Text(
                    'Pindai Ulang',
                    style: TextStyle(fontSize: 11),
                  ),
                ),
              ],
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Batal'),
          ),
          FilledButton(
            onPressed: () async {
              final raw = ctrl.text.trim();
              final rawRaspi = raspiCtrl.text.trim();
              final prefs = await SharedPreferences.getInstance();
              if (rawRaspi.isNotEmpty) {
                await prefs.setString('semaiku_raspi_capture_url', rawRaspi);
              }
              if (raw.isNotEmpty) {
                final normalized = normalizeServerUrl(raw);
                await prefs.setString('semaiku_server_url', normalized);
                if (!ctx.mounted) return;
                setState(() {
                  _serverBaseUrl = normalized;
                  if (rawRaspi.isNotEmpty) {
                    _raspiCaptureUrl = rawRaspi;
                  }
                  _isServerOnline = false;
                });
                Navigator.pop(ctx);
                _autoDiscoverServer(showFeedback: true);
              } else if (rawRaspi.isNotEmpty && ctx.mounted) {
                setState(() => _raspiCaptureUrl = rawRaspi);
                Navigator.pop(ctx);
              }
            },
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.primary,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            child: const Text('Simpan & Tes'),
          ),
        ],
      ),
    );
  }

  void _showConnectionErrorDialog() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Row(
          children: [
            Icon(Icons.wifi_off_rounded, color: Colors.red),
            SizedBox(width: 8),
            Text(
              'Laptop Belum Terhubung',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'HP belum dapat menemukan server AI di laptop.',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: AppColors.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              '1. Buka folder server di laptop, lalu klik 2x "jalankan_server.bat".\n'
              '2. Pastikan HP dan laptop terhubung ke jaringan Wi-Fi yang sama.\n'
              '3. Tekan tombol "Cari Otomatis" di bawah ini.',
              style: TextStyle(
                fontSize: 11.5,
                color: AppColors.textSecondary,
                height: 1.45,
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Tutup'),
          ),
          FilledButton.icon(
            onPressed: () {
              Navigator.pop(ctx);
              _autoDiscoverServer(showFeedback: true);
            },
            icon: const Icon(Icons.radar_rounded, size: 16),
            label: const Text('Cari Otomatis'),
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.primary,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _showInvalidImageDialog(String title, String message) {
    if (!mounted) return;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Row(
          children: [
            const Icon(Icons.warning_amber_rounded, color: Color(0xFFD97706)),
            const SizedBox(width: 8),
            Text(
              title,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
            ),
          ],
        ),
        content: Text(
          message,
          style: const TextStyle(fontSize: 12.5, height: 1.45),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.primary,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            child: const Text('Foto Ulang'),
          ),
        ],
      ),
    );
  }

  Future<void> _analyzeTop() async {
    if (_topImage == null) return;

    // Pastikan server online atau cari otomatis terlebih dahulu
    if (!_isServerOnline) {
      await _autoDiscoverServer();
      if (!_isServerOnline) {
        _showConnectionErrorDialog();
        return;
      }
    }

    setState(() {
      _isAnalyzingTop = true;
      _topResult = null;
      _topAnnotatedImageBase64 = null;
    });

    try {
      final uri = Uri.parse('$_serverBaseUrl/api/predict/top');
      final request = http.MultipartRequest('POST', uri);
      // Header wajib untuk Cloudflare Tunnel / ngrok (mencegah challenge/warning HTML)
      request.headers['User-Agent'] = 'SemaiKuApp/1.0';
      request.headers['Accept'] = 'application/json';
      request.headers['ngrok-skip-browser-warning'] = 'true';

      final bytes = await _topImage!.readAsBytes();
      request.files.add(
        http.MultipartFile.fromBytes(
          'file',
          bytes,
          filename: _topImage!.name.isNotEmpty
              ? _topImage!.name
              : 'top_view.jpg',
        ),
      );

      final streamedResponse = await request.send().timeout(
        const Duration(seconds: 60),
      );
      final response = await http.Response.fromStream(streamedResponse);

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        final totalKotak = (data['total_kotak'] ?? data['total_tanaman'] ?? 0) as num;
        final bijiDeteksi =
            (data['biji_terdeteksi'] ?? data['total_tanaman'] ?? 0) as num;

        if (totalKotak <= 0 && bijiDeteksi <= 0) {
          setState(() {
            _isAnalyzingTop = false;
            _isServerOnline = true;
            _topResult = null;
            _topAnnotatedImageBase64 = null;
          });
          _showInvalidImageDialog(
            'Gambar Tidak Valid',
            'Tidak ada objek tray atau bibit yang terdeteksi pada foto Sisi Atas. Pastikan foto mengarah ke tray/bibit dengan pencahayaan yang cukup.',
          );
          return;
        }

        final kotakKosong = data['kotak_kosong'] ?? 0;
        final dayaKecambah = data['daya_kecambah'] ?? 100.0;

        setState(() {
          _isAnalyzingTop = false;
          _isServerOnline = true;
          _topAnnotatedImageBase64 = data['annotated_image'] as String?;
          _showTopAnnotated = true;
          _topResult = {
            'status': data['status_keseluruhan'] ?? 'Normal',
            'tipe_foto': data['framing_type'] ?? 'Fleksibel',
            'total_kotak': '$totalKotak Lubang',
            'biji_terdeteksi': '$bijiDeteksi Biji ($dayaKecambah%)',
            'kotak_kosong': '$kotakKosong Lubang',
            'bibit_normal':
                '${data['normal']} Bibit (${data['persentase_normal']}%)',
            'etiolasi_ringan': '${data['etiolasi_ringan']} Bibit',
            'etiolasi_berat': '${data['etiolasi_berat']} Bibit',
            'catatan': data['rekomendasi'] ?? '',
          };
        });

        if (mounted) {
          showAppSnackBar(
            context,
            'Analisis selesai: $bijiDeteksi bibit diidentifikasi dari $totalKotak kotak!',
          );
        }
      } else {
        throw Exception('Server error: HTTP ${response.statusCode}');
      }
    } on TimeoutException {
      if (!mounted) return;
      setState(() => _isAnalyzingTop = false);
      showAppSnackBar(
        context,
        'Waktu analisis habis (timeout 60 dtk). Coba ulangi atau pastikan laptop tidak sedang berat.',
        icon: Icons.timer_off_rounded,
        iconColor: const Color(0xFFF87171),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isAnalyzingTop = false;
        _isServerOnline = false;
      });
      _showConnectionErrorDialog();
    }
  }

  Future<void> _analyzeSide() async {
    if (_sideImage == null) return;

    if (!_isServerOnline) {
      await _autoDiscoverServer();
      if (!_isServerOnline) {
        _showConnectionErrorDialog();
        return;
      }
    }

    setState(() {
      _isAnalyzingSide = true;
      _sideResult = null;
      _sideAnnotatedImageBase64 = null;
    });

    try {
      final uri = Uri.parse('$_serverBaseUrl/api/predict/side');
      final request = http.MultipartRequest('POST', uri);
      request.headers['User-Agent'] = 'SemaiKuApp/1.0';
      request.headers['Accept'] = 'application/json';
      request.headers['ngrok-skip-browser-warning'] = 'true';

      final bytes = await _sideImage!.readAsBytes();
      request.files.add(
        http.MultipartFile.fromBytes(
          'file',
          bytes,
          filename: _sideImage!.name.isNotEmpty
              ? _sideImage!.name
              : 'side_view.jpg',
        ),
      );

      final streamedResponse = await request.send().timeout(
        const Duration(seconds: 60),
      );
      final response = await http.Response.fromStream(streamedResponse);

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        final totalTanaman =
            (data['total_tanaman'] ?? data['biji_terdeteksi'] ?? 0) as num;

        if (totalTanaman <= 0) {
          setState(() {
            _isAnalyzingSide = false;
            _isServerOnline = true;
            _sideResult = null;
            _sideAnnotatedImageBase64 = null;
          });
          _showInvalidImageDialog(
            'Gambar Tidak Valid',
            'Tidak ada objek bibit tanaman yang terdeteksi pada foto Sisi Samping. Pastikan batang bibit terlihat jelas dan tidak buram.',
          );
          return;
        }

        final avgHeight = data['tinggi_rata_rata'] ?? 0.0;
        final normalCnt = data['normal'] ?? 0;
        final ringanCnt = data['etiolasi_ringan'] ?? 0;
        final beratCnt = data['etiolasi_berat'] ?? 0;
        final pctNormal = data['persentase_normal'] ?? 0.0;

        setState(() {
          _isAnalyzingSide = false;
          _isServerOnline = true;
          _sideAnnotatedImageBase64 = data['annotated_image'] as String?;
          _showSideAnnotated = true;
          _sideResult = {
            'status': data['status_keseluruhan'] ?? 'Normal',
            'biji_terdeteksi': '$totalTanaman Biji',
            'bibit_normal': '$normalCnt Biji ($pctNormal%)',
            'tinggi_rata_rata': '$avgHeight cm',
            'etiolasi_ringan': '$ringanCnt Biji',
            'etiolasi_berat': '$beratCnt Biji',
            'catatan': data['rekomendasi'] ?? '',
          };
        });

        if (mounted) {
          showAppSnackBar(
            context,
            'Analisis Samping selesai: $totalTanaman biji terdeteksi!',
          );
        }
      } else {
        throw Exception('Server error: HTTP ${response.statusCode}');
      }
    } on TimeoutException {
      if (!mounted) return;
      setState(() => _isAnalyzingSide = false);
      showAppSnackBar(
        context,
        'Waktu analisis sisi samping habis (timeout 60 dtk). Coba ulangi.',
        icon: Icons.timer_off_rounded,
        iconColor: const Color(0xFFF87171),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isAnalyzingSide = false;
        _isServerOnline = false;
      });
      _showConnectionErrorDialog();
    }
  }

  void _openInteractiveZoomDialog({
    required XFile imageFile,
    String? annotatedBase64,
    required bool isTop,
  }) {
    showDialog(
      context: context,
      builder: (ctx) {
        bool showAnnotatedInDialog =
            annotatedBase64 != null && annotatedBase64.isNotEmpty;
        final TransformationController transformController =
            TransformationController();

        return StatefulBuilder(
          builder: (context, setDialogState) {
            Widget currentImage;
            if (showAnnotatedInDialog && annotatedBase64 != null) {
              final base64Clean = annotatedBase64.replaceFirst(
                RegExp(r'data:image\/[a-z]+;base64,'),
                '',
              );
              final bytes = base64Decode(base64Clean);
              currentImage = Image.memory(
                bytes,
                width: double.infinity,
                height: double.infinity,
                fit: BoxFit.contain,
              );
            } else {
              if (kIsWeb) {
                currentImage = Image.network(
                  imageFile.path,
                  width: double.infinity,
                  height: double.infinity,
                  fit: BoxFit.contain,
                );
              } else {
                currentImage = Image.file(
                  File(imageFile.path),
                  width: double.infinity,
                  height: double.infinity,
                  fit: BoxFit.contain,
                );
              }
            }

            return Dialog.fullscreen(
              backgroundColor: const Color(0xFF0F172A),
              child: SafeArea(
                child: Stack(
                  children: [
                    // Interactive Zoom & Pan Area
                    Positioned.fill(
                      child: InteractiveViewer(
                        transformationController: transformController,
                        minScale: 0.5,
                        maxScale: 8.0,
                        boundaryMargin: const EdgeInsets.all(120),
                        child: Center(
                          child: GestureDetector(
                            onDoubleTap: () {
                              if (transformController.value
                                      .getMaxScaleOnAxis() >
                                  1.2) {
                                transformController.value = Matrix4.identity();
                              } else {
                                transformController.value = Matrix4.identity()
                                  ..scale(2.5);
                              }
                            },
                            child: currentImage,
                          ),
                        ),
                      ),
                    ),

                    // Top Bar
                    Positioned(
                      top: 10,
                      left: 12,
                      right: 12,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.75),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: Colors.white24),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Row(
                              children: [
                                const Icon(
                                  Icons.zoom_in_rounded,
                                  color: Colors.white,
                                  size: 20,
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  isTop
                                      ? 'Detail Hasil Sisi Atas'
                                      : 'Detail Sisi Samping',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 13,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ],
                            ),
                            Row(
                              children: [
                                if (annotatedBase64 != null &&
                                    annotatedBase64.isNotEmpty) ...[
                                  InkWell(
                                    onTap: () {
                                      setDialogState(() {
                                        showAnnotatedInDialog =
                                            !showAnnotatedInDialog;
                                      });
                                    },
                                    borderRadius: BorderRadius.circular(8),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 5,
                                      ),
                                      decoration: BoxDecoration(
                                        color: showAnnotatedInDialog
                                            ? AppColors.primary
                                            : const Color(0xFF334155),
                                        borderRadius: BorderRadius.circular(8),
                                      ),
                                      child: Text(
                                        showAnnotatedInDialog
                                            ? 'Deteksi AI'
                                            : 'Foto Asli',
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 11,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                ],
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(
                                    Icons.close_rounded,
                                    color: Colors.white,
                                    size: 22,
                                  ),
                                  onPressed: () => Navigator.pop(ctx),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),

                    // Bottom Floating Zoom Controls & Hint
                    Positioned(
                      bottom: 16,
                      left: 20,
                      right: 20,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.8),
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(color: Colors.white24),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(
                                    Icons.remove_circle_outline_rounded,
                                    color: Colors.white,
                                    size: 20,
                                  ),
                                  tooltip: 'Zoom Out',
                                  onPressed: () {
                                    final current = transformController.value
                                        .getMaxScaleOnAxis();
                                    final next = (current / 1.3).clamp(
                                      0.5,
                                      8.0,
                                    );
                                    transformController.value =
                                        Matrix4.identity()..scale(next);
                                  },
                                ),
                                const SizedBox(width: 4),
                                InkWell(
                                  onTap: () {
                                    transformController.value =
                                        Matrix4.identity();
                                  },
                                  child: const Padding(
                                    padding: EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 4,
                                    ),
                                    child: Text(
                                      'Reset (100%)',
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(
                                    Icons.add_circle_outline_rounded,
                                    color: Colors.white,
                                    size: 20,
                                  ),
                                  tooltip: 'Zoom In',
                                  onPressed: () {
                                    final current = transformController.value
                                        .getMaxScaleOnAxis();
                                    final next = (current * 1.3).clamp(
                                      0.5,
                                      8.0,
                                    );
                                    transformController.value =
                                        Matrix4.identity()..scale(next);
                                  },
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.6),
                              borderRadius: BorderRadius.circular(6),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildImagePreview({
    required XFile imageFile,
    String? annotatedBase64,
    required bool showAnnotated,
    required VoidCallback onToggleAnnotated,
    required VoidCallback onZoomTap,
  }) {
    final hasAnnotated = annotatedBase64 != null && annotatedBase64.isNotEmpty;

    Widget imageWidget;
    if (hasAnnotated && showAnnotated) {
      final base64Clean = annotatedBase64.replaceFirst(
        RegExp(r'data:image\/[a-z]+;base64,'),
        '',
      );
      final bytes = base64Decode(base64Clean);
      imageWidget = Image.memory(
        bytes,
        width: double.infinity,
        height: 320,
        fit: BoxFit.contain,
      );
    } else {
      if (kIsWeb) {
        imageWidget = Image.network(
          imageFile.path,
          width: double.infinity,
          height: 320,
          fit: BoxFit.contain,
        );
      } else {
        imageWidget = Image.file(
          File(imageFile.path),
          width: double.infinity,
          height: 320,
          fit: BoxFit.contain,
        );
      }
    }

    return Container(
      height: 320,
      width: double.infinity,
      decoration: BoxDecoration(
        color: const Color(0xFF0F172A),
        borderRadius: BorderRadius.circular(14),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: Stack(
          alignment: Alignment.center,
          children: [
            // 1. Gambar Utama dengan Zoom Interaktif Langsung di Kartu
            Positioned.fill(
              child: InteractiveViewer(
                clipBehavior: Clip.antiAlias,
                minScale: 1.0,
                maxScale: 6.0,
                child: Center(child: imageWidget),
              ),
            ),

            // 2. Tombol Layar Penuh (Zoom Maksimal) di Pojok Kanan Bawah
            Positioned(
              bottom: 8,
              right: 8,
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: onZoomTap,
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.8),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: Colors.white24, width: 0.8),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.fullscreen_rounded,
                          size: 16,
                          color: Colors.white,
                        ),
                        SizedBox(width: 4),
                        Text(
                          'Layar Penuh',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),

            // Toggle Deteksi AI vs Foto Asli
            if (hasAnnotated)
              Positioned(
                bottom: 8,
                left: 8,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.8),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      InkWell(
                        onTap: () {
                          if (!showAnnotated) onToggleAnnotated();
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: showAnnotated
                                ? AppColors.primary
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: const Text(
                            'Deteksi AI',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      InkWell(
                        onTap: () {
                          if (showAnnotated) onToggleAnnotated();
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: !showAnnotated
                                ? AppColors.primary
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: const Text(
                            'Foto Asli',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildCameraSlotCard({
    required String title,
    required String subtitle,
    required IconData icon,
    required XFile? imageFile,
    required bool isAnalyzing,
    required Map<String, String>? result,
    String? annotatedBase64,
    bool showAnnotated = true,
    VoidCallback? onToggleAnnotated,
    required VoidCallback onTakePhoto,
    required VoidCallback onPickGallery,
    required VoidCallback onCaptureRaspi,
    bool isCapturingRaspi = false,
    required VoidCallback onAnalyze,
    required VoidCallback onRetake,
  }) {
    return Container(
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: imageFile != null
              ? AppColors.primary.withValues(alpha: 0.4)
              : AppColors.outlineLight,
          width: imageFile != null ? 1.5 : 1.0,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.03),
            blurRadius: 10,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header Slot
          Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: AppColors.primaryContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, color: AppColors.primary, size: 20),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w800,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    Text(
                      subtitle,
                      style: const TextStyle(
                        fontSize: 11,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              if (imageFile != null)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFFECFDF5),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: const Color(0xFFA7F3D0)),
                  ),
                  child: const Text(
                    'Foto Siap',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFF047857),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 14),

          // Area Gambar / Jepret Kamera
          if (imageFile == null)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 16),
              decoration: BoxDecoration(
                color: AppColors.surface,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: AppColors.outlineLight,
                  style: BorderStyle.solid,
                ),
              ),
              child: Column(
                children: [
                  Icon(
                    Icons.add_a_photo_outlined,
                    size: 40,
                    color: AppColors.primary.withValues(alpha: 0.7),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Belum ada foto bibit',
                    style: TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 13,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  const Text(
                    'Fleksibel: Bisa 1 tray, sebagian bibit, atau close-up',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11,
                      color: AppColors.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: onTakePhoto,
                          style: FilledButton.styleFrom(
                            backgroundColor: AppColors.primary,
                            padding: const EdgeInsets.symmetric(vertical: 11),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(11),
                            ),
                          ),
                          icon: const Icon(Icons.camera_alt_rounded, size: 16),
                          label: const Text(
                            'Kamera HP',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: onPickGallery,
                          style: OutlinedButton.styleFrom(
                            foregroundColor: AppColors.textPrimary,
                            side: const BorderSide(color: AppColors.outline),
                            padding: const EdgeInsets.symmetric(vertical: 11),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(11),
                            ),
                          ),
                          icon: const Icon(
                            Icons.photo_library_outlined,
                            size: 16,
                            color: AppColors.primary,
                          ),
                          label: const Text(
                            'Pilih Galeri',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: isCapturingRaspi ? null : onCaptureRaspi,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: AppColors.primary,
                        side: BorderSide(
                          color: AppColors.primary.withValues(alpha: 0.45),
                        ),
                        padding: const EdgeInsets.symmetric(vertical: 11),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(11),
                        ),
                      ),
                      icon: isCapturingRaspi
                          ? const SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.videocam_rounded, size: 17),
                      label: Text(
                        isCapturingRaspi
                            ? 'Mengambil dari Raspi...'
                            : 'Kamera Raspi',
                        style: const TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            )
          else ...[
            // Tampilan Foto (Asli / Anotasi AI)
            ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: Stack(
                children: [
                  _buildImagePreview(
                    imageFile: imageFile,
                    annotatedBase64: annotatedBase64,
                    showAnnotated: showAnnotated,
                    onToggleAnnotated: onToggleAnnotated ?? () {},
                    onZoomTap: () => _openInteractiveZoomDialog(
                      imageFile: imageFile,
                      annotatedBase64: annotatedBase64,
                      isTop: title.contains('Atas'),
                    ),
                  ),
                  Positioned(
                    top: 8,
                    right: 8,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        InkWell(
                          onTap: isCapturingRaspi ? null : onCaptureRaspi,
                          borderRadius: BorderRadius.circular(999),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: AppColors.primary.withValues(alpha: 0.88),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (isCapturingRaspi)
                                  const SizedBox(
                                    width: 12,
                                    height: 12,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Colors.white,
                                    ),
                                  )
                                else
                                  const Icon(
                                    Icons.videocam_rounded,
                                    color: Colors.white,
                                    size: 14,
                                  ),
                                const SizedBox(width: 4),
                                Text(
                                  isCapturingRaspi ? 'Mengambil...' : 'Raspi',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        InkWell(
                          onTap: onRetake,
                          borderRadius: BorderRadius.circular(999),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.65),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: const Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.refresh_rounded,
                                  color: Colors.white,
                                  size: 14,
                                ),
                                SizedBox(width: 4),
                                Text(
                                  'Foto Ulang',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),

            // Tombol Analisis
            if (result == null)
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: isAnalyzing ? null : onAnalyze,
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.primary,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  icon: isAnalyzing
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Icon(Icons.analytics_outlined, size: 18),
                  label: Text(
                    isAnalyzing
                        ? 'Memproses AI di Laptop...'
                        : 'Mulai Analisis $title',
                    style: const TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 12.5,
                    ),
                  ),
                ),
              ),

            // Turun Hasil Analisis
            if (result != null) ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: const Color(0xFFF0FDF4),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: const Color(0xFFBBF7D0)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Row(
                          children: [
                            Icon(
                              Icons.check_circle_rounded,
                              size: 16,
                              color: Color(0xFF16A34A),
                            ),
                            SizedBox(width: 6),
                            Text(
                              'Hasil Analisis AI',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w800,
                                color: Color(0xFF15803D),
                              ),
                            ),
                          ],
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xFFDCFCE7),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(color: const Color(0xFF86EFAC)),
                          ),
                          child: Text(
                            result['status'] ?? 'Normal',
                            style: const TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w800,
                              color: Color(0xFF166534),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const Divider(height: 16, color: Color(0xFFDCFCE7)),
                    if (result.containsKey('total_kotak')) ...[
                      Container(
                        padding: const EdgeInsets.symmetric(
                          vertical: 9,
                          horizontal: 8,
                        ),
                        margin: const EdgeInsets.only(bottom: 10),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: const Color(0xFFDCFCE7)),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                children: [
                                  const Text(
                                    'TOTAL KOTAK',
                                    style: TextStyle(
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w700,
                                      color: Color(0xFF0284C7),
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    result['total_kotak'] ?? '-',
                                    style: const TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w800,
                                      color: Color(0xFF0F172A),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Container(
                              width: 1,
                              height: 26,
                              color: const Color(0xFFE2E8F0),
                            ),
                            Expanded(
                              child: Column(
                                children: [
                                  const Text(
                                    'BIJI TUMBUH',
                                    style: TextStyle(
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w700,
                                      color: Color(0xFF16A34A),
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    result['biji_terdeteksi'] ?? '-',
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w800,
                                      color: Color(0xFF0F172A),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Container(
                              width: 1,
                              height: 26,
                              color: const Color(0xFFE2E8F0),
                            ),
                            Expanded(
                              child: Column(
                                children: [
                                  const Text(
                                    'KOTAK KOSONG',
                                    style: TextStyle(
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w700,
                                      color: Color(0xFF64748B),
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    result['kotak_kosong'] ?? '-',
                                    style: const TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w800,
                                      color: Color(0xFF0F172A),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ] else if (result.containsKey('biji_terdeteksi')) ...[
                      // Banner 3 Kolom Sisi Samping (Langsung Biji tanpa Kotak)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          vertical: 9,
                          horizontal: 8,
                        ),
                        margin: const EdgeInsets.only(bottom: 10),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: const Color(0xFFDCFCE7)),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                children: [
                                  const Text(
                                    'BIJI TERDETEKSI',
                                    style: TextStyle(
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w700,
                                      color: Color(0xFF0284C7),
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    result['biji_terdeteksi'] ?? '-',
                                    style: const TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w800,
                                      color: Color(0xFF0F172A),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Container(
                              width: 1,
                              height: 26,
                              color: const Color(0xFFE2E8F0),
                            ),
                            Expanded(
                              child: Column(
                                children: [
                                  const Text(
                                    'BIBIT NORMAL',
                                    style: TextStyle(
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w700,
                                      color: Color(0xFF16A34A),
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    result['bibit_normal'] ?? '-',
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w800,
                                      color: Color(0xFF0F172A),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Container(
                              width: 1,
                              height: 26,
                              color: const Color(0xFFE2E8F0),
                            ),
                            Expanded(
                              child: Column(
                                children: [
                                  const Text(
                                    'TINGGI RERATA',
                                    style: TextStyle(
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w700,
                                      color: Color(0xFFD97706),
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    result['tinggi_rata_rata'] ?? '-',
                                    style: const TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w800,
                                      color: Color(0xFF0F172A),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    ...result.entries
                        .where(
                          (e) =>
                              e.key != 'status' &&
                              e.key != 'catatan' &&
                              e.key != 'total_kotak' &&
                              e.key != 'biji_terdeteksi' &&
                              e.key != 'kotak_kosong' &&
                              (result.containsKey('total_kotak') ||
                                  (e.key != 'bibit_normal' &&
                                      e.key != 'tinggi_rata_rata')),
                        )
                        .map(
                          (e) => Padding(
                            padding: const EdgeInsets.only(bottom: 5),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(
                                  e.key.replaceAll('_', ' ').toUpperCase(),
                                  style: const TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color: Color(0xFF475569),
                                  ),
                                ),
                                Text(
                                  e.value,
                                  style: const TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w800,
                                    color: Color(0xFF0F172A),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                    if (result['catatan'] != null &&
                        result['catatan']!.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: const Color(0xFFDCFCE7)),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Icon(
                              Icons.lightbulb_outline_rounded,
                              size: 15,
                              color: AppColors.primary,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                result['catatan']!,
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: Color(0xFF334155),
                                  height: 1.35,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 10),

              // Menu Ambil / Upload Foto Baru Setelah Analisis
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: onTakePhoto,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: AppColors.primary,
                        side: const BorderSide(color: AppColors.primary),
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      icon: const Icon(Icons.camera_alt_rounded, size: 15),
                      label: const Text(
                        'Foto Kamera Baru',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: onPickGallery,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: AppColors.textPrimary,
                        side: const BorderSide(color: AppColors.outline),
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      icon: const Icon(Icons.photo_library_outlined, size: 15),
                      label: const Text(
                        'Upload Galeri Baru',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bothAnalyzed = _topResult != null && _sideResult != null;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 32),
      children: [
        // Ringkasan Header & Status Server Laptop (Auto-Discovery Live Indicator)
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: AppColors.outlineLight),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: AppColors.primaryContainer,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Icon(
                  Icons.camera_rounded,
                  color: AppColors.primary,
                  size: 22,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Expanded(
                          child: Text(
                            'Monitoring Visual Kamera',
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w800,
                              color: AppColors.textPrimary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        // Status server minimalis (tanpa border), klik untuk hubungkan ulang
                        InkWell(
                          onTap: () => _autoDiscoverServer(showFeedback: true),
                          onLongPress: _showServerConfigDialog,
                          borderRadius: BorderRadius.circular(6),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 2,
                            ),
                            child: Text(
                              _isDiscoveringServer
                                  ? 'Menghubungkan...'
                                  : _isServerOnline
                                  ? 'Server Terhubung'
                                  : 'Server Mati',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                color: _isServerOnline
                                    ? const Color(0xFF16A34A)
                                    : _isDiscoveringServer
                                    ? const Color(0xFFCA8A04)
                                    : const Color(0xFFDC2626),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        // Slot 1: Sisi Atas (Terhubung ke AI Laptop)
        _buildCameraSlotCard(
          title: 'Sisi Atas (Top View)',
          subtitle: 'YOLO26n + MobileNetV2 (Deteksi kanopi daun)',
          icon: Icons.grid_view_rounded,
          imageFile: _topImage,
          isAnalyzing: _isAnalyzingTop,
          result: _topResult,
          annotatedBase64: _topAnnotatedImageBase64,
          showAnnotated: _showTopAnnotated,
          onToggleAnnotated: () {
            setState(() => _showTopAnnotated = !_showTopAnnotated);
          },
          onTakePhoto: () =>
              _pickImage(isTop: true, source: ImageSource.camera),
          onPickGallery: () =>
              _pickImage(isTop: true, source: ImageSource.gallery),
          onCaptureRaspi: () => _captureFromRaspi(isTop: true),
          isCapturingRaspi: _isCapturingTopRaspi,
          onAnalyze: _analyzeTop,
          onRetake: () => _pickImage(isTop: true, source: ImageSource.camera),
        ),
        const SizedBox(height: 14),

        // Slot 2: Sisi Samping
        _buildCameraSlotCard(
          title: 'Sisi Samping (Side View)',
          subtitle: 'YOLO26n-Seg (Pengukuran tinggi cm & kekokohan batang)',
          icon: Icons.height_rounded,
          imageFile: _sideImage,
          isAnalyzing: _isAnalyzingSide,
          result: _sideResult,
          annotatedBase64: _sideAnnotatedImageBase64,
          showAnnotated: _showSideAnnotated,
          onToggleAnnotated: () {
            setState(() => _showSideAnnotated = !_showSideAnnotated);
          },
          onTakePhoto: () =>
              _pickImage(isTop: false, source: ImageSource.camera),
          onPickGallery: () =>
              _pickImage(isTop: false, source: ImageSource.gallery),
          onCaptureRaspi: () => _captureFromRaspi(isTop: false),
          isCapturingRaspi: _isCapturingSideRaspi,
          onAnalyze: _analyzeSide,
          onRetake: () => _pickImage(isTop: false, source: ImageSource.camera),
        ),
        const SizedBox(height: 14),

        // Kesimpulan Menyeluruh (muncul jika dua-duanya selesai dianalisis)
        if (bothAnalyzed)
          Container(
            padding: const EdgeInsets.all(15),
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                colors: [Color(0xFFE8F5E9), Color(0xFFC8E6C9)],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: const Color(0xFFA5D6A7), width: 1.5),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Row(
                      children: [
                        Icon(
                          Icons.verified_rounded,
                          color: AppColors.primary,
                          size: 22,
                        ),
                        SizedBox(width: 8),
                        Text(
                          'Evaluasi Menyeluruh Selesai',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w800,
                            color: AppColors.onPrimaryContainer,
                          ),
                        ),
                      ],
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.primary,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: const Text(
                        'SELESAI',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 9.5,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Text(
                  'Data Sisi Atas (AI Laptop) dan Sisi Samping telah berhasil dianalisis. Parameter bibit terdokumentasi lengkap dan sistem inkubator SemaiKu siap mengoptimalkan siklus penyiraman serta pencahayaan.',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: Color(0xFF1B5E20),
                    height: 1.35,
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
