import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../data/env.dart';
import '../data/ledger.dart';
import '../data/settings.dart';
import '../data/tally_prompts.dart';
import 'api.dart';
import 'notifications.dart';
import 'session.dart';

/// A purchase the Shortcuts action had to hold back (signed out, offline, or the server refused the phone's credential).
class QueuedPurchase {
  const QueuedPurchase({required this.id, required this.merchant, required this.amount, required this.occurredAt, this.name});
  final String id;
  final String merchant;
  final String amount;
  final String? name;
  final String occurredAt;
  factory QueuedPurchase.fromMap(Map m) => QueuedPurchase(id: '${m['id']}', merchant: '${m['merchant']}', amount: '${m['amount']}', occurredAt: '${m['occurred_at']}',
      name: m['name'] is String ? m['name'] as String : null);
  Map<String, dynamic> toBody() => {'merchant': merchant, 'amount': amount, if (name != null && name!.isNotEmpty) 'name': name, 'occurred_at': occurredAt};
}

/// The bridge to the native "Log Apple Card purchase" action (ios/Runner/LogExpenseIntent.swift). [channel] is replaceable for tests.
class CaptureBridge {
  CaptureBridge([MethodChannel? channel]) : _ch = channel ?? const MethodChannel('tick/capture');
  final MethodChannel _ch;
  Future<bool> hasCredential() async { try { return await _ch.invokeMethod<bool>('hasCredential') ?? false; } catch (_) { return false; } }
  Future<bool> setCredential(String token, String api) async { try { return await _ch.invokeMethod<bool>('setCredential', {'token': token, 'api': api}) ?? false; } catch (_) { return false; } }
  Future<void> clearCredential() async { try { await _ch.invokeMethod('clearCredential'); } catch (_) {} }
  Future<List<QueuedPurchase>> queue() async {
    try { return [for (final m in (await _ch.invokeMethod<List>('queue')) ?? const []) QueuedPurchase.fromMap(m as Map)]; } catch (_) { return const []; }
  }
  Future<void> ack(List<String> ids) async { try { await _ch.invokeMethod('ack', {'ids': ids}); } catch (_) {} }
}

final captureBridgeProvider = Provider<CaptureBridge>((ref) => CaptureBridge());

class CaptureService {
  CaptureService(this.ref);
  final Ref ref;

  /// On launch and on sign-in: make sure this phone has its capture credential, then send anything the action queued.
  Future<int> sync() async {
    if (ref.read(userIdProvider) == null || ref.read(settingsProvider).demoMode) return 0;
    final b = ref.read(captureBridgeProvider);
    if (!await b.hasCredential()) {
      try {
        final j = await ref.read(apiProvider).post('/ingest/device-token');
        final token = j['token'] as String?;
        if (token != null) await b.setCredential(token, Env.apiBaseUrl);
      } catch (_) {/* next launch */}
    }
    return flush();
  }

  /// Sends the held purchases as the signed-in me. Each one leaves the queue only after Tick confirmed it; Tick treats a resend as the same
  /// purchase (same merchant, amount and purchase time), so a crash between send and ack can't count it twice.
  Future<int> flush() async {
    final b = ref.read(captureBridgeProvider);
    final api = ref.read(apiProvider);
    final done = <String>[];
    for (final p in await b.queue()) {
      try {
        await api.post('/ingest/me', p.toBody());
        done.add(p.id);
      } on ApiException catch (e) {
        if (e.status == 422) { done.add(p.id); continue; }       // unreadable: Tick logged it; retrying forever helps nothing
        break;
      } catch (_) {
        break;
      }
    }
    if (done.isNotEmpty) {
      await b.ack(done);
      ref.invalidate(tallyPromptsProvider);
      ref.read(ledgerProvider.notifier).refresh();
    }
    return done.length;
  }

  Future<void> signedOut() => ref.read(captureBridgeProvider).clearCredential();

  /// Asked once, in context, from the setup screen. Remembered, so the screen never asks twice.
  Future<bool> askNotifications() async {
    ref.read(settingsProvider.notifier).update((s) => s.copyWith(captureNotificationsAsked: true));
    return ref.read(notificationServiceProvider).requestPermission();
  }
}

final captureServiceProvider = Provider<CaptureService>(CaptureService.new);
