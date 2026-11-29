import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';

import '../notification_service.dart';
import 'firebase_sync_service.dart';

/// Handler pesan FCM ketika aplikasi berada di background atau terminated.
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  await FirebaseSyncService.instance.init();
  debugPrint('[FCM Background] ${message.messageId}: ${message.notification?.title}');
}

/// Mengelola izin notifikasi, registrasi token FCM ke Firestore,
/// dan penerimaan pesan notifikasi saat aplikasi di foreground.
class FcmService {
  FcmService._();
  static final FcmService instance = FcmService._();

  bool _initialized = false;
  StreamSubscription<String>? _tokenRefreshSub;
  StreamSubscription<RemoteMessage>? _foregroundSub;

  Future<void> init() async {
    if (_initialized || !FirebaseSyncService.instance.isReady) return;

    try {
      final messaging = FirebaseMessaging.instance;
      final settings = await messaging.requestPermission(
        alert: true,
        badge: true,
        sound: true,
      );

      if (settings.authorizationStatus == AuthorizationStatus.denied) {
        debugPrint('[FCM] Izin notifikasi ditolak oleh pengguna');
        return;
      }

      if (!kIsWeb) {
        await messaging.subscribeToTopic(
          FirebaseSyncService.defaultIncubatorId,
        );
      }

      final token = await messaging.getToken();
      if (token != null) {
        await _saveToken(token);
      }

      _tokenRefreshSub = messaging.onTokenRefresh.listen(_saveToken);

      _foregroundSub = FirebaseMessaging.onMessage.listen((message) {
        final title =
            message.notification?.title ?? message.data['title']?.toString();
        final body =
            message.notification?.body ?? message.data['body']?.toString();
        if (title != null && body != null) {
          NotificationService.instance.show(
            id: DateTime.now().millisecondsSinceEpoch ~/ 1000,
            title: title,
            body: body,
          );
        }
      });

      _initialized = true;
      debugPrint('[FCM] Siap menerima push notification');
    } catch (e) {
      debugPrint('[FCM] Gagal inisialisasi: $e');
    }
  }

  Future<void> _saveToken(String token) async {
    if (!FirebaseSyncService.instance.isReady) return;
    await FirebaseFirestore.instance.collection('fcm_tokens').doc(token).set({
      'token': token,
      'platform': kIsWeb ? 'web' : defaultTargetPlatform.name,
      'subscribedIncubators': [FirebaseSyncService.defaultIncubatorId],
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  void dispose() {
    _tokenRefreshSub?.cancel();
    _foregroundSub?.cancel();
  }
}
