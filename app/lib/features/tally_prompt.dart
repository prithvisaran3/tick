import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../data/ledger.dart';
import '../data/review_snooze.dart';
import '../data/tally_prompts.dart';
import '../data/tally_store.dart';
import '../design/theme.dart';
import '../design/tokens.g.dart';
import '../design/widgets/core.dart';
import '../design/widgets/more.dart';
import '../domain/money.dart';
import '../domain/payday.dart';
import '../domain/tally.dart';
import '../services/haptics.dart';
import 'common.dart';
import 'review.dart';
import 'tally_manage.dart' show showUndo;

/// A notification payload `tally:<transaction id>` opens that purchase's question; anything else isn't ours. Never trusted as a path.
String? tallyRoute(String payload) {
  final m = RegExp(r'^tally:([0-9a-f-]{36})$').firstMatch(payload);
  return m == null ? null : '/tally-prompt/${m.group(1)}';
}

/// Prompts for purchases not already split some other way ("Split it another way", or Split this from the purchase): those stop asking.
List<TallyPrompt> unsplit(List<TallyPrompt> prompts, List<TallyExpense> expenses) {
  final split = {for (final e in expenses) if (e.transactionId != null) e.transactionId};
  return [for (final p in prompts) if (!split.contains(p.txnId)) p];
}

/// The prompt as a Yes/No question, so it gets the review card, its sheet and its "Not sure" snooze.
ReviewQ tallyQuestion(TallyPrompt p) => ReviewQ(
      key: 'tally:${p.txnId}', kind: 'Tally', question: 'Was this for Tally?', line: p.prompt.replaceAll('. Split it in Tally?', '.'),
      reason: 'It looks like something you share: you\'ve split here before, or it\'s the kind of purchase you split.',
      txnIds: [p.txnId], confidence: p.suggestGroup != null ? 0.86 : 0.7,
      yes: ReviewAnswer('Split it', 'Opens the split with the amount filled in. Nothing is saved until you tap Split.', (r) async {},
          interactive: (context, ref) => showQuickSplit(context, ref, p)),
      no: ReviewAnswer('No', 'It stays yours alone. Say No here three times and Tick stops asking about this place.', (r) => r.read(tallyPromptsProvider.notifier).answer(p.txnId, 'no')),
    );

/// Home, top: the newest "Was this for Tally?" from the last week, unless snoozed with "Not sure". Nothing when there isn't one.
class TallyPromptCard extends ConsumerWidget {
  const TallyPromptCard({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final q = homeTallyQuestion(ref);
    if (q == null) return const SizedBox.shrink();
    return Padding(padding: const EdgeInsets.only(bottom: TickSpace.x3), child: ReviewCard(key: ValueKey(q.key), q: q));
  }
}

ReviewQ? homeTallyQuestion(WidgetRef ref) {
  final now = ref.watch(clockProvider)();
  final snoozes = ref.watch(reviewSnoozesProvider);
  for (final p in unsplit(homePrompts(ref.watch(tallyPromptsProvider).value ?? const [], now), ref.watch(tallyProvider).expenses)) {
    final q = tallyQuestion(p);
    switch (snoozeState(snoozes[q.key], now)) {
      case SnoozeState.fresh: return q;
      case SnoozeState.stillUnsure: return q.unsure();
      case SnoozeState.hidden: continue;
    }
  }
  return null;
}

/// The deep link from the notification: that purchase's question, or a plain line when it's already answered.
class TallyPromptScreen extends ConsumerWidget {
  const TallyPromptScreen({super.key, required this.txnId});
  final String txnId;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final prompts = ref.watch(tallyPromptsProvider);
    final p = prompts.value?.where((x) => x.txnId == txnId).firstOrNull;
    return TickScreen(child: ListView(children: [
      ScreenTitle('Split it?', onBack: () => context.canPop() ? context.pop() : context.go('/')),
      if (prompts.isLoading && !prompts.hasValue) const ListSkeleton(rows: 2)
      else if (p == null) const EmptyState('Already answered', 'This purchase isn\'t waiting on a split anymore.', icon: 'tally')
      else ReviewCard(q: tallyQuestion(p), onDone: () { if (context.canPop()) context.pop(); }),
    ]));
  }
}

Future<void> showQuickSplit(BuildContext context, WidgetRef ref, TallyPrompt p) => showTickSheet<void>(context, builder: (_) => _QuickSplit(p: p));

/// One tap to split: the suggested group first, everyone in it evenly, the amount filled in. Undo on the toast.
class _QuickSplit extends ConsumerStatefulWidget {
  const _QuickSplit({required this.p});
  final TallyPrompt p;
  @override
  ConsumerState<_QuickSplit> createState() => _QuickSplitState();
}

class _QuickSplitState extends ConsumerState<_QuickSplit> {
  String? _group;
  bool _busy = false;
  String? _error;

  List<TallyGroup> _groups(TallyState t) {
    final live = t.groups.where((g) => !g.archived).toList();
    // the group I split here last, then the ones I use most
    int uses(TallyGroup g) => t.expenses.where((e) => e.groupId == g.id).length;
    live.sort((a, b) => a.id == widget.p.suggestGroup ? -1 : b.id == widget.p.suggestGroup ? 1 : uses(b).compareTo(uses(a)));
    return live;
  }

  Future<void> _save(TallyGroup g) async {
    setState(() { _busy = true; _error = null; });
    final t = ref.read(tallyProvider);
    final people = [me, ...g.memberIds];
    final shares = splitEqual(widget.p.amountCents, people);
    final when = ref.read(ledgerProvider).txns.where((x) => x.id == widget.p.txnId).firstOrNull?.occurredAt ?? widget.p.createdAt;
    final n = ref.read(tallyProvider.notifier);
    final ok = await n.saveExpense(TallyExpense(id: '', groupId: g.id, description: widget.p.merchant.isEmpty ? 'Purchase' : widget.p.merchant, amountCents: widget.p.amountCents,
        paidBy: me, shares: shares, spentOn: dayOnly(when), transactionId: widget.p.txnId));
    if (!mounted) return;
    if (!ok) { setState(() { _busy = false; _error = n.lastError ?? 'That didn\'t save. Check your connection and try again.'; }); return; }
    TickHaptics.instance.confirm();
    final saved = ref.read(tallyProvider).expenses.where((e) => e.transactionId == widget.p.txnId && e.groupId == g.id).lastOrNull;
    final overlay = Overlay.of(context, rootOverlay: true);
    try { await ref.read(tallyPromptsProvider.notifier).answer(widget.p.txnId, 'yes'); } catch (_) {/* the split is saved either way */}
    if (mounted) Navigator.of(context).pop();
    final yours = shares[me] ?? 0;
    showUndo(overlay, 'Split with ${g.name}. Your share ${formatCents(yours)}', () async {
      if (saved != null) await ref.read(tallyProvider.notifier).deleteExpense(saved.id);
    });
    if (t.groups.isEmpty) return;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final t = ref.watch(tallyProvider);
    final groups = _groups(t);
    final pick = groups.where((g) => g.id == _group).firstOrNull ?? groups.firstOrNull;
    final each = pick == null ? 0 : splitEqual(widget.p.amountCents, [me, ...pick.memberIds])[me] ?? 0;
    return SingleChildScrollView(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
      Text('Split ${formatCents(widget.p.amountCents)}', style: context.ts(TickType.title)),
      const SizedBox(height: 2),
      Text(widget.p.merchant, style: context.ts(TickType.body, color: c.textSecondary)),
      const SizedBox(height: TickSpace.x3),
      if (groups.isEmpty)
        Text('Start a tally first, then splits take one tap.', style: context.ts(TickType.body, color: c.textSecondary))
      else Wrap(spacing: 8, runSpacing: 8, children: [
        for (final g in groups.take(6)) TickChip(g.name, icon: 'tally', on: g.id == pick?.id, onTap: _busy ? null : () { TickHaptics.instance.selection(); setState(() => _group = g.id); }),
      ]),
      if (pick != null) ...[
        const SizedBox(height: TickSpace.x3),
        Semantics(liveRegion: true, child: Text('Evenly with ${pick.memberIds.length + 1} people · your share ${formatCents(each)}', style: context.ts(TickType.body))),
      ],
      if (_error != null) Padding(padding: const EdgeInsets.only(top: TickSpace.x2), child: Text(_error!, style: context.ts(TickType.bodyS, color: c.alert))),
      const SizedBox(height: TickSpace.x4),
      if (pick != null) PillButton('Split with ${pick.name}', busy: _busy, onTap: () => _save(pick))
      else PillButton('Open Tally', style: PillStyle.quiet, onTap: () { Navigator.of(context).pop(); context.push('/tally'); }),
      if (pick != null) Center(child: Pressable(
        onTap: () { Navigator.of(context).pop(); context.push('/tally/split/${widget.p.txnId}'); }, semanticLabel: 'Split it another way',
        child: Padding(padding: const EdgeInsets.all(12), child: Text('Split it another way', style: context.ts(TickType.bodyS, color: c.textSecondary))),
      )),
    ]));
  }
}
