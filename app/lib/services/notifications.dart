import 'dart:async';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;
import '../domain/notification_plan.dart';

/// Taps on a notification (payload 'payday' or 'incoming'); the app shell routes them.
final StreamController<String> notificationTaps = StreamController<String>.broadcast();

/// All reminders are scheduled ON-DEVICE. Re-planned whenever data changes.
class NotificationService {
  final _plugin = FlutterLocalNotificationsPlugin();
  bool _ready = false;

  Future<void> init() async {
    if (_ready) return;
    tzdata.initializeTimeZones();
    try {
      final name = await FlutterTimezone.getLocalTimezone();
      tz.setLocalLocation(tz.getLocation(name.identifier));
    } catch (_) {
      tz.setLocalLocation(tz.getLocation('America/New_York'));
    }
    await _plugin.initialize(
      settings: const InitializationSettings(iOS: DarwinInitializationSettings(requestAlertPermission: false, requestBadgePermission: false, requestSoundPermission: false)),
      onDidReceiveNotificationResponse: (r) { final p = r.payload; if (p != null && p.isNotEmpty) notificationTaps.add(p); },
    );
    _ready = true;
  }

  bool _launchTaken = false;
  /// The payload of the notification that opened Tick from closed (a tap while it's running arrives on [notificationTaps] instead). Once.
  Future<String?> launchPayload() async {
    if (_launchTaken) return null;
    _launchTaken = true;
    try {
      await init();
      final d = await _plugin.getNotificationAppLaunchDetails();
      final p = d?.notificationResponse?.payload;
      return d?.didNotificationLaunchApp == true && p != null && p.isNotEmpty ? p : null;
    } catch (_) {
      return null;
    }
  }

  Future<bool> requestPermission() async {
    await init();
    final ios = _plugin.resolvePlatformSpecificImplementation<IOSFlutterLocalNotificationsPlugin>();
    return await ios?.requestPermissions(alert: true, sound: true, badge: false) ?? false;
  }

  Future<void> apply(List<PlannedNotification> plan) async {
    try {
      await init();
      await _plugin.cancelAll();
      for (final n in plan) {
        await _plugin.zonedSchedule(
          id: n.id, title: n.title, body: n.body, scheduledDate: tz.TZDateTime.from(n.when, tz.local),
          notificationDetails: const NotificationDetails(iOS: DarwinNotificationDetails(presentAlert: true, presentSound: true)),
          payload: n.payload,
          androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
          matchDateTimeComponents: n.repeatWeekly ? DateTimeComponents.dayOfWeekAndTime : null,
        );
      }
    } catch (_) {
      // Notifications are a convenience; never break the app.
    }
  }
}

final notificationServiceProvider = Provider<NotificationService>((ref) => NotificationService());
