import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tick/data/review_snooze.dart';
import 'package:tick/data/tally_prompts.dart';
import 'package:tick/data/tally_store.dart';
import 'package:tick/domain/tally.dart';
import 'package:tick/features/review.dart';
import 'package:tick/features/tally_prompt.dart';
import 'golden_harness.dart';

Widget nav(Widget child) => Navigator(onGenerateRoute: (_) => PageRouteBuilder<void>(pageBuilder: (_, _, _) => child));
const txn = 'aaaaaaaa-0000-0000-0000-000000000001';

class _Prompts extends TallyPrompts {
  _Prompts(this.list);
  final List<TallyPrompt> list;
  final answers = <(String, String)>[];
  @override
  Future<List<TallyPrompt>> build() async => list;
  @override
  Future<void> answer(String txnId, String answer) async { answers.add((txnId, answer)); state = AsyncData([for (final p in state.value!) if (p.txnId != txnId) p]); }
}

TallyPrompt prompt(DateTime at, {String id = txn, String? group}) => TallyPrompt(txnId: id, merchant: 'Chipotle', amountCents: 4218, prompt: '\$42.18 at Chipotle. Split it in Tally?', createdAt: at, suggestGroup: group);

void main() {
  setUpAll(loadFonts);

  test('newest first on Home for a week, then the review list', () {
    final now = DateTime(2026, 11, 29, 12);
    final all = [prompt(now.subtract(const Duration(hours: 2))), prompt(now.subtract(const Duration(days: 8)), id: 'old')];
    expect(homePrompts(all, now).map((p) => p.txnId), [txn]);
    expect(reviewPrompts(all, now).map((p) => p.txnId), ['old']);
  });

  test('a purchase already split another way stops asking', () {
    final p = [prompt(DateTime(2026, 11, 4)), prompt(DateTime(2026, 11, 4), id: 'other')];
    final e = TallyExpense(id: 'x', groupId: 'g', description: 'Chipotle', amountCents: 4218, paidBy: 'me', shares: const {'me': 4218}, spentOn: DateTime(2026, 11, 4), transactionId: txn);
    expect(unsplit(p, [e]).map((x) => x.txnId), ['other']);
  });

  test('the notification payload is only ever a transaction id', () {
    expect(tallyRoute('tally:$txn'), '/tally-prompt/$txn');
    expect(tallyRoute('tally:../../profile'), isNull);
    expect(tallyRoute('payday'), isNull);
  });

  for (final (w, dark) in [(320.0, true), (430.0, false), (320.0, false), (430.0, true)]) {
    testWidgets('Home card: the purchase, Split it, No, Not sure ($w ${dark ? 'dark' : 'light'})', (t) async {
      final c = await demoContainer(overrides: [tallyPromptsProvider.overrideWith(() => _Prompts([prompt(DateTime(2026, 11, 4, 8))]))]);
      addTearDown(c.dispose);
      await pumpGolden(t, frame(c, nav(const SingleChildScrollView(child: TallyPromptCard())), dark: dark), width: w);
      expect(find.text('Was this for Tally?'), findsOneWidget);
      expect(find.text('\$42.18 at Chipotle.'), findsOneWidget);
      expect(find.text('Split it'), findsOneWidget);
      expect(find.text('Not sure'), findsOneWidget);
      await expectLater(find.byType(TallyPromptCard), matchesGoldenFile('goldens/tally-prompt.${w.toInt()}.${dark ? 'dark' : 'light'}.png'));
    });
  }

  testWidgets('Split it opens the quick split: suggested group first, even, one tap, undo', (t) async {
    final p = _Prompts([prompt(DateTime(2026, 11, 4, 8), group: 'g-room')]);
    final c = await demoContainer(overrides: [tallyPromptsProvider.overrideWith(() => p)]);
    addTearDown(c.dispose);
    await c.read(tallyProvider.notifier).refresh();
    final before = c.read(tallyProvider).expenses.length;
    await pumpGolden(t, frame(c, nav(const SingleChildScrollView(child: TallyPromptCard())), dark: true), height: 1200);
    await t.tap(find.text('Split it'));
    await t.pumpAndSettle();
    expect(find.text('Split \$42.18'), findsOneWidget);
    expect(find.text('Split with Roommates'), findsOneWidget);
    await expectLater(find.byType(Navigator).first, matchesGoldenFile('goldens/tally-quick-split.png'));
    await t.tap(find.text('Split with Roommates'));
    await t.pump(const Duration(milliseconds: 400));
    final added = c.read(tallyProvider).expenses.where((e) => e.transactionId == txn).toList();
    expect(added.length, 1);
    expect(added.single.amountCents, 4218);
    expect(added.single.shares.values.fold<int>(0, (a, b) => a + b), 4218);
    expect(p.answers, [(txn, 'yes')]);
    expect(c.read(tallyProvider).expenses.length, before + 1);
    expect(find.textContaining('Split with Roommates. Your share'), findsOneWidget);
    await t.tap(find.text('Undo'));
    await t.pump(const Duration(milliseconds: 400));
    expect(c.read(tallyProvider).expenses.where((e) => e.transactionId == txn), isEmpty);
    await t.pump(const Duration(seconds: 6));
  });

  testWidgets('No teaches the merchant; Not sure snoozes and the card goes', (t) async {
    final p = _Prompts([prompt(DateTime(2026, 11, 4, 8)), prompt(DateTime(2026, 11, 4, 7), id: 'bbbbbbbb-0000-0000-0000-000000000002')]);
    final c = await demoContainer(overrides: [tallyPromptsProvider.overrideWith(() => p)]);
    addTearDown(c.dispose);
    await pumpGolden(t, frame(c, nav(const SingleChildScrollView(child: TallyPromptCard())), dark: true));
    await t.tap(find.text('No'));
    await t.pump(const Duration(milliseconds: 300));
    expect(p.answers, [(txn, 'no')]);
    await t.tap(find.text('Not sure'));
    await t.pump(const Duration(milliseconds: 300));
    expect(c.read(reviewSnoozesProvider).containsKey('tally:bbbbbbbb-0000-0000-0000-000000000002'), isTrue);
    expect(find.text('Was this for Tally?'), findsNothing);
    await t.pump(const Duration(seconds: 6));
  });

  testWidgets('older than a week: in the Activity review list, not on Home', (t) async {
    final c = await demoContainer(overrides: [tallyPromptsProvider.overrideWith(() => _Prompts([prompt(DateTime(2026, 10, 20))]))]);
    addTearDown(c.dispose);
    await c.read(tallyPromptsProvider.future);
    expect(c.read(reviewQuestionsProvider).where((q) => q.kind == 'Tally').length, 1);
    await pumpGolden(t, frame(c, nav(const TallyPromptCard()), dark: true));
    expect(find.text('Was this for Tally?'), findsNothing);
  });

  testWidgets('deep link: the question, or Already answered', (t) async {
    final c = await demoContainer(overrides: [tallyPromptsProvider.overrideWith(() => _Prompts([prompt(DateTime(2026, 11, 4, 8))]))]);
    addTearDown(c.dispose);
    await pumpGolden(t, frame(c, nav(const TallyPromptScreen(txnId: txn)), dark: true));
    expect(find.text('Was this for Tally?'), findsOneWidget);
  });

  testWidgets('deep link to a purchase that is no longer waiting', (t) async {
    final c = await demoContainer(overrides: [tallyPromptsProvider.overrideWith(() => _Prompts(const []))]);
    addTearDown(c.dispose);
    await pumpGolden(t, frame(c, nav(const TallyPromptScreen(txnId: txn)), dark: true));
    expect(find.text('Already answered'), findsOneWidget);
  });

  testWidgets('largest text, Reduce Motion and VoiceOver at 320', (t) async {
    final c = await demoContainer(overrides: [tallyPromptsProvider.overrideWith(() => _Prompts([prompt(DateTime(2026, 11, 4, 8))]))]);
    addTearDown(c.dispose);
    final h = t.ensureSemantics();
    await pumpGolden(t, MediaQuery(data: const MediaQueryData(textScaler: TextScaler.linear(2.0), disableAnimations: true),
        child: frame(c, nav(const SingleChildScrollView(child: TallyPromptCard())), dark: true)), width: 320);
    expect(t.takeException(), isNull);
    expect(find.bySemanticsLabel(RegExp('Split it')), findsWidgets);
    h.dispose();
  });
}
