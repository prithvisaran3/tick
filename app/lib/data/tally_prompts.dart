import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../services/api.dart';
import 'ledger.dart';
import 'remote.dart';
import 'settings.dart';

/// "Was this for Tally?" for one purchase: the server asked because it looks shareable (see api/app/tally_prompt.py).
class TallyPrompt {
  const TallyPrompt({required this.txnId, required this.merchant, required this.amountCents, required this.prompt, required this.createdAt, this.suggestGroup});
  final String txnId;
  final String merchant;
  final int amountCents;
  final String prompt;
  final DateTime createdAt;
  final String? suggestGroup;
  factory TallyPrompt.fromJson(Map<String, dynamic> j) => TallyPrompt(txnId: j['txn_id'] as String, merchant: (j['merchant'] ?? '') as String,
      amountCents: (j['amount_cents'] as num).toInt(), prompt: j['prompt'] as String, createdAt: DateTime.parse(j['created_at'] as String).toLocal(), suggestGroup: j['suggest_group'] as String?);
}

/// How long a prompt stays at the top of Home before it moves to the review list in Activity.
const tallyPromptHomeDays = 7;

class TallyPrompts extends AsyncNotifier<List<TallyPrompt>> {
  @override
  Future<List<TallyPrompt>> build() async {
    ref.watch(ledgerRevisionProvider);
    final r = ref.watch(remoteProvider);
    if (r == null || ref.watch(settingsProvider.select((s) => s.demoMode))) return const [];
    try {
      final rows = await r.db.from('tally_prompts').select('txn_id,merchant,amount_cents,prompt,created_at,suggest_group').eq('status', 'pending').order('created_at', ascending: false).limit(50);
      return [for (final j in rows) TallyPrompt.fromJson(j)];
    } catch (_) {
      return const [];          // a question is never worth an error on Home
    }
  }

  /// Yes (after the split saved), No (teaches the merchant), or dismiss. Gone from the list at once; back if the server didn't take it.
  Future<void> answer(String txnId, String answer) async {
    final before = state.value ?? const <TallyPrompt>[];
    state = AsyncData([for (final p in before) if (p.txnId != txnId) p]);
    if (ref.read(remoteProvider) == null || ref.read(settingsProvider).demoMode) return;
    try {
      await ref.read(apiProvider).post('/tally/prompts/$txnId/answer', {'answer': answer});
    } catch (e) {
      state = AsyncData(before);
      rethrow;
    }
  }
}

final tallyPromptsProvider = AsyncNotifierProvider<TallyPrompts, List<TallyPrompt>>(TallyPrompts.new);

/// The newest prompts still young enough for Home, newest first; the rest belong to the review list.
List<TallyPrompt> homePrompts(List<TallyPrompt> all, DateTime now) => [for (final p in all) if (now.difference(p.createdAt).inDays < tallyPromptHomeDays) p];
List<TallyPrompt> reviewPrompts(List<TallyPrompt> all, DateTime now) => [for (final p in all) if (now.difference(p.createdAt).inDays >= tallyPromptHomeDays) p];
