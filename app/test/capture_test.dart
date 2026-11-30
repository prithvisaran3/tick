import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tick/data/settings.dart';
import 'package:tick/features/apple_card_capture.dart';
import 'package:tick/services/api.dart';
import 'package:tick/services/capture.dart';
import 'golden_harness.dart';

/// The native side, in memory: a Keychain queue that only loses an item on ack.
class FakeNative {
  final queue = <Map<String, dynamic>>[];
  String? token;
  final ch = const MethodChannel('tick/capture-test');
  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, (call) async {
      final a = (call.arguments as Map?) ?? const {};
      switch (call.method) {
        case 'hasCredential': return token != null;
        case 'setCredential': token = a['token'] as String; return true;
        case 'clearCredential': token = null; return true;
        case 'queue': return [for (final q in queue) Map<String, dynamic>.from(q)];
        case 'ack': final ids = (a['ids'] as List).cast<String>(); queue.removeWhere((q) => ids.contains(q['id'])); return true;
      }
      return null;
    });
  }
}

class FakeApi implements Api {
  FakeApi(this.fail);
  final Set<String> fail;          // merchants that fail: 'net' = offline, '422' = unreadable
  final sent = <Map<String, dynamic>>[];
  int minted = 0;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
  @override
  Future<Map<String, dynamic>> post(String path, [Map<String, dynamic>? body, Duration timeout = const Duration(seconds: 30)]) async {
    if (path == '/ingest/device-token') { minted++; return {'token': 'td_new'}; }
    final m = body!['merchant'] as String;
    if (fail.contains(m)) throw ApiException(m == '422' ? 422 : 0, 'x', offline: m != '422');
    sent.add(body);
    return {'ok': true, 'ask_tally': false};
  }
  @override
  Future<Map<String, dynamic>> get(String path, {Duration timeout = const Duration(seconds: 15)}) async => {'last': {'at': '2026-11-04T07:00:00Z', 'cents': 1240, 'merchant': 'Sweetgreen'}};
}

Map<String, dynamic> q(String id, String merchant) => {'id': id, 'merchant': merchant, 'amount': '\$12.40', 'name': 'Apple Card', 'occurred_at': '2026-11-03T18:00:00Z'};

void main() {
  setUpAll(loadFonts);

  test('the queue is sent in order, each item leaves only after Tick took it, and a failure stops the run', () async {
    final n = FakeNative()..install()..queue.addAll([q('1', 'Sweetgreen'), q('2', 'net'), q('3', 'Chipotle')]);
    final api = FakeApi({'net'});
    final c = await demoContainer(demo: false, overrides: [captureBridgeProvider.overrideWithValue(CaptureBridge(n.ch)), apiProvider.overrideWithValue(api)]);
    addTearDown(c.dispose);
    expect(await c.read(captureServiceProvider).flush(), 1);
    expect(n.queue.map((x) => x['id']), ['2', '3']);                         // offline at the second: nothing after it is tried, nothing is lost
    expect(api.sent.single, {'merchant': 'Sweetgreen', 'amount': '\$12.40', 'name': 'Apple Card', 'occurred_at': '2026-11-03T18:00:00Z'});
    api.fail.clear();
    expect(await c.read(captureServiceProvider).flush(), 2);
    expect(n.queue, isEmpty);
    expect(await c.read(captureServiceProvider).flush(), 0);                 // nothing left to send twice
  });

  test('an unreadable purchase leaves the queue instead of retrying forever', () async {
    final n = FakeNative()..install()..queue.addAll([q('1', '422'), q('2', 'Chipotle')]);
    final c = await demoContainer(demo: false, overrides: [captureBridgeProvider.overrideWithValue(CaptureBridge(n.ch)), apiProvider.overrideWithValue(FakeApi({'422'}))]);
    addTearDown(c.dispose);
    expect(await c.read(captureServiceProvider).flush(), 2);
    expect(n.queue, isEmpty);
  });

  test('signing out takes the credential off the phone', () async {
    final n = FakeNative()..install()..token = 'td_old';
    final c = await demoContainer(demo: false, overrides: [captureBridgeProvider.overrideWithValue(CaptureBridge(n.ch)), apiProvider.overrideWithValue(FakeApi({}))]);
    addTearDown(c.dispose);
    await c.read(captureServiceProvider).signedOut();
    expect(n.token, isNull);
  });

  test('the status line', () {
    final now = DateTime(2026, 11, 29, 14);
    expect(lastCaptureLine(null, now), 'Nothing received yet');
    expect(lastCaptureLine((cents: 1240, merchant: 'Sweetgreen', at: DateTime(2026, 11, 29, 12)), now), 'Last purchase: \$12.40 at Sweetgreen, 2 hours ago');
  });

  for (final (w, dark) in [(320.0, true), (430.0, false)]) {
    testWidgets('setup: three steps, Open Shortcuts, notifications asked once ($w ${dark ? 'dark' : 'light'})', (t) async {
      final c = await demoContainer(demo: false, overrides: [lastCaptureProvider.overrideWith((ref) async => (cents: 1240, merchant: 'Sweetgreen', at: DateTime(2026, 11, 4, 7)))]);
      addTearDown(c.dispose);
      await pumpGolden(t, frame(c, const AppleCardCaptureScreen(), dark: dark), width: w, height: 1000);
      expect(find.textContaining('Last purchase: \$12.40 at Sweetgreen'), findsOneWidget);
      expect(find.text('Open Shortcuts'), findsOneWidget);
      expect(find.text('Turn on notifications'), findsOneWidget);
      await expectLater(find.byType(AppleCardCaptureScreen), matchesGoldenFile('goldens/apple-card-capture.${w.toInt()}.${dark ? 'dark' : 'light'}.png'));
      c.read(settingsProvider.notifier).update((s) => s.copyWith(captureNotificationsAsked: true));
      await t.pump();
      expect(find.text('Turn on notifications'), findsNothing);   // asked once, never again
    });
  }
}
