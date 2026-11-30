import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';
import '../data/ledger.dart';
import '../data/remote.dart';
import '../data/settings.dart';
import '../design/theme.dart';
import '../design/tokens.g.dart';
import '../design/widgets/core.dart';
import '../design/widgets/more.dart';
import '../domain/bank_status.dart';
import '../domain/money.dart';
import '../services/api.dart';
import '../services/capture.dart';
import '../services/haptics.dart';

/// The last Apple Card purchase Tick received: what, how much, and when.
typedef LastCapture = ({int cents, String merchant, DateTime at});

Duration? _noRetry(int _, Object _) => null;

final lastCaptureProvider = FutureProvider<LastCapture?>((ref) async {
  ref.watch(ledgerRevisionProvider);
  if (ref.watch(remoteProvider) == null || ref.watch(settingsProvider.select((s) => s.demoMode))) return null;
  final j = (await ref.read(apiProvider).get('/ingest/last'))['last'] as Map?;
  if (j == null) return null;
  return (cents: (j['cents'] as num).toInt(), merchant: '${j['merchant']}', at: DateTime.parse(j['at'] as String).toLocal());
}, retry: _noRetry);

String lastCaptureLine(LastCapture? c, DateTime now) => c == null ? 'Nothing received yet' : 'Last purchase: ${formatCents(c.cents)} at ${c.merchant}, ${ago(c.at, now)}';

/// Profile > Banks and cards > Apple Card capture. iOS doesn't let an app make an automation, so this is the shortest setup: the Wallet
/// trigger and one Tick action.
class AppleCardCaptureScreen extends ConsumerStatefulWidget {
  const AppleCardCaptureScreen({super.key});
  @override
  ConsumerState<AppleCardCaptureScreen> createState() => _AppleCardCaptureScreenState();
}

class _AppleCardCaptureScreenState extends ConsumerState<AppleCardCaptureScreen> {
  bool? _allowed;

  Future<void> _ask() async {
    TickHaptics.instance.selection();
    final ok = await ref.read(captureServiceProvider).askNotifications();
    if (mounted) setState(() => _allowed = ok);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final now = ref.watch(clockProvider)();
    final last = ref.watch(lastCaptureProvider);
    final asked = ref.watch(settingsProvider.select((s) => s.captureNotificationsAsked));
    Widget step(int n, String t) => Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Container(width: 26, height: 26, alignment: Alignment.center, decoration: BoxDecoration(color: c.surface2, shape: BoxShape.circle),
              child: Text('$n', style: context.ts(TickType.monoS, size: 13))),
          const SizedBox(width: 12),
          Expanded(child: Text(t, style: context.ts(TickType.body))),
        ]));
    return TickScreen(child: ListView(padding: const EdgeInsets.only(bottom: 40), children: [
      ScreenTitle('Apple Card capture', onBack: () => context.pop()),
      Semantics(liveRegion: true, child: Text(switch (last) {
        AsyncData(:final value) => lastCaptureLine(value, now),
        AsyncError() => 'Couldn\'t check the last purchase. Pull to try again.',
        _ => 'Checking the last purchase…',
      }, style: context.ts(TickType.body, color: c.textSecondary))),
      const SizedBox(height: TickSpace.x3),
      TickCard(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Set it up once, in Shortcuts', style: context.ts(TickType.title, size: 16)),
        const SizedBox(height: 6),
        step(1, 'Shortcuts → Automation → + → Wallet → Apple Card → Run Immediately.'),
        step(2, 'Add the action "Log Apple Card purchase" from Tick.'),
        step(3, 'Set Merchant, Amount and Name to the Shortcut Input\'s Merchant, Amount and Name. Done.'),
      ])),
      const SizedBox(height: TickSpace.x3),
      PillButton('Open Shortcuts', icon: 'arrow-out', onTap: () async {
        TickHaptics.instance.selection();
        await launchUrl(Uri.parse('shortcuts://'), mode: LaunchMode.externalApplication);
      }),
      const SizedBox(height: TickSpace.x3),
      if (_allowed == true) Text('Notifications are on. Tick asks "Split it in Tally?" right after a purchase that looks shared.', style: context.ts(TickType.bodyS, color: c.textSecondary))
      else if (_allowed == false || asked) Text('Tick asks on the Home screen instead. To get a notification too, allow it in Settings → Tick → Notifications.', style: context.ts(TickType.bodyS, color: c.textSecondary))
      else PillButton('Turn on notifications', style: PillStyle.quiet, onTap: _ask),
      if (_allowed == null && !asked) Padding(padding: const EdgeInsets.only(top: 6), child: Text('So Tick can ask "Split it in Tally?" right after a shared purchase.', style: context.ts(TickType.bodyS, color: c.textSecondary))),
      const SizedBox(height: TickSpace.x4),
      Pressable(
        onTap: () => context.push('/import'), semanticLabel: 'Import the monthly Apple Card statement',
        child: Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Text('Import the monthly statement instead  ›', style: context.ts(TickType.body))),
      ),
      Text('Set up the URL Shortcut before? It keeps working; this action replaces it and needs no token.', style: context.ts(TickType.bodyS, color: c.textSecondary)),
    ]));
  }
}
