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
  Future<void>? _initFuture;
  StreamSubscription<String>? _tokenRefreshSub;
  StreamSubscription<RemoteMessage>? _foregroundSub;

  Future<void> init() {
    if (_initialized || !FirebaseSyncService.instance.isReady) {
      return Future.value();
    }
    return _initFuture ??= _performInit();
  }

  Future<void> _performInit() async {
    try {
      // Pastikan channel notifikasi high-importance sudah dibuat di Android sejak awal.
      await NotificationService.instance.init(requestPermission: false);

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

      _tokenRefreshSub ??= messaging.onTokenRefresh.listen(_saveToken);

      _foregroundSub ??= FirebaseMessaging.onMessage.listen((message) {
        final title =
            message.notification?.title ?? message.data['title']?.toString();
        final body =
            message.notification?.body ?? message.data['body']?.toString();
        if (title != null && body != null) {
          final tag = message.data['tag']?.toString() ??
              message.data['type']?.toString() ??
              title;
          NotificationService.instance.show(
            id: _notificationIdForTag(tag),
            title: title,
            body: body,
          );
        }
      });

      _initialized = true;
      debugPrint('[FCM] Siap menerima push notification');
    } catch (e) {
      debugPrint('[FCM] Gagal inisialisasi: $e');
    } finally {
      if (!_initialized) {
        _initFuture = null;
      }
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

  int _notificationIdForTag(String tag) {
    switch (tag) {
      case 'fan':
        return 1;
      case 'sprayer':
        return 2;
      case 'lamp1':
      case 'lamp':
        return 3;
      case 'lamp2':
        return 4;
      default:
        return tag.hashCode & 0x7FFFFFFF;
    }
  }

  void dispose() {
    _tokenRefreshSub?.cancel();
    _foregroundSub?.cancel();
  }
}
