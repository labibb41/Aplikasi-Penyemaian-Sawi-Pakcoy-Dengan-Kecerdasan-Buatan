import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

class NotificationService {
  NotificationService._();
  static final NotificationService instance = NotificationService._();

  static const String actuatorChannelId = 'semaiku_actuator_channel';
  static const String actuatorChannelName = 'Status Aktuator & Fuzzy';
  static const String actuatorChannelDescription =
      'Notifikasi perubahan kipas, sprayer, dan lampu';

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  bool _initialized = false;
  Future<void>? _initFuture;

  Future<void> init({bool requestPermission = true}) {
    if (kIsWeb || _initialized) return Future.value();
    return _initFuture ??= _performInit(requestPermission: requestPermission);
  }

  Future<void> _performInit({required bool requestPermission}) async {
    try {
      const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
      const initSettings = InitializationSettings(android: androidInit);

      await _plugin.initialize(settings: initSettings);

      final androidPlugin = _plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
      await androidPlugin?.createNotificationChannel(
        const AndroidNotificationChannel(
          actuatorChannelId,
          actuatorChannelName,
          description: actuatorChannelDescription,
          importance: Importance.high,
          playSound: true,
          enableVibration: true,
        ),
      );
      if (requestPermission) {
        await androidPlugin?.requestNotificationsPermission();
      }

      _initialized = true;
    } finally {
      if (!_initialized) {
        _initFuture = null;
      }
    }
  }

  Future<void> show({
    required int id,
    required String title,
    required String body,
  }) async {
    if (kIsWeb) return;
    if (!_initialized) {
      await init(requestPermission: false);
    }
    if (!_initialized) return;

    final androidDetails = AndroidNotificationDetails(
      actuatorChannelId,
      actuatorChannelName,
      channelDescription: actuatorChannelDescription,
      importance: Importance.high,
      priority: Priority.high,
      showWhen: true,
      when: DateTime.now().millisecondsSinceEpoch,
    );

    final details = NotificationDetails(android: androidDetails);
    await _plugin.show(
      id: id,
      title: title,
      body: body,
      notificationDetails: details,
    );
  }
}