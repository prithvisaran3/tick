# Tick v5.1: "Was this for Tally?"

Branch `feat/tally-prompt`. A purchase on Apple Card reaches Tick, the server decides in code whether it looks shareable, and if so Tick asks once:
a notification from the Shortcuts action, and a card at the top of Home. Yes splits it in one tap; No teaches the merchant.

## Flow
```
Wallet "When Apple Card is tapped"
  └─ Shortcuts action "Log Apple Card purchase" (App Intent, runs in the background)
       ├─ POST /ingest/device   (device credential from the Keychain)      ← same core as POST /ingest (URL + X-Tick-Token, kept as fallback)
       │     core: parse → dedupe/reconcile → insert → should_ask(facts) → tally_prompts row → {ask_tally, prompt, txn_id}
       ├─ ask_tally → local notification "$42.18 at Chipotle. Split it in Tally?" → tap → /tally-prompt/<txn>
       └─ offline / no credential → Keychain queue → flushed on next launch (same ref + purchase time → never counted twice)
App: Home top card (newest pending first, ≤ 7 days) → Yes: quick-split sheet · No: merchant learns · Not sure: existing snooze
     older than 7 days → the normal review list in Activity
```

## Data
- `tally_prompts` (one per transaction): user, txn, merchant key, amount, prompt text, suggested group, status `pending | yes | no | dismissed`,
  created/answered at. Server-written; the app reads it (RLS, owner select) and answers through the API. "No" ×3 at a merchant key stops asking.
- `ingest_tokens.scope` gains `device`: a per-phone capture credential minted by the signed-in session, kept in the Keychain for the intent.
- SQL `tick_tally_prompt_facts(uid, merchant key)`: one round trip for every fact the rule needs.

## Rules (`api/app/tally_prompt.py`, pure, tested)
Ask only for an inserted (not merged) spend. Never for Rent, Subscriptions, Transfers, Loan payment, Fees, Utilities, Phone, Income, gas
merchants, or a merchant answered No three times. Ask when there is Tally history at this merchant (an expense or a split transaction), or Tally
history in this category, or the category is Restaurants / Groceries / Travel / Fun / Food delivery and the amount is $15 or more.

## Decisions (also in DECISIONS.md)
- The intent authenticates with a per-device capture credential, not the Supabase session: refreshing the session from the intent would rotate the
  refresh token under the running app and can revoke the session (sign-out). The credential is minted by the signed-in app, never shown, revocable.
- The URL path keeps working; its response gains `ask_tally`, `prompt`, `txn_id` (old Shortcuts ignore extra fields).
- Notification permission is asked once, in Profile > Apple Card capture, never at launch (the old launch prompt is removed).

## Phases
1 rules + API · 2 Home card + quick split · 3 App Intent, queue, notification, Profile guide · 4 tools/install_phones.sh · finish.

## Log
### Phase 1: the API decides
- `api/app/tally_prompt.py`: `should_ask` (pure) and `decide`. Cheap refusals (duplicate, refund, transfer, never-split category, gas) cost no query;
  otherwise one RPC (`tick_tally_prompt_facts`) and one insert. No model call on this path. Tested for every false case and for one round trip.
- `capture()` in `api/app/ingest.py` is the shared core for `/ingest` (URL + X-Tick-Token, unchanged for old Shortcuts), `/ingest/device`
  (the native action, X-Tick-Device) and `/ingest/me` (the app sending purchases the action queued). All three return
  `{ok, status, ask_tally, prompt, txn_id}`; `prompt` and `txn_id` only when it asks, so a duplicate and a "don't ask" look the same.
- One Wallet purchase has one ref on both paths (`applepay_ref`: merchant as Wallet named it + cents), and a queued purchase carries the time it
  was bought, so it is recognised as the same purchase hours later.
- `POST /ingest/device-token` mints the phone's credential (scope `device`; a new one revokes the old; the URL token is untouched).
  `GET /ingest/last` feeds the setup screen. `POST /tally/prompts/{txn}/answer` records yes / no / dismiss.
- Migration `20261128000001_tally_prompts.sql`; SQL tests `supabase/tests/tally_prompt.sql`.
### Phase 2: the card
- `tallyPromptsProvider` reads pending prompts (RLS, mine only). The newest from the last 7 days sits at the top of Home as a review card
  ("Was this for Tally?", "$42.18 at Chipotle.", Split it / No / Not sure); older ones join the Activity review list. "Not sure" is the existing
  7-day snooze. The notification payload `tally:<txn>` opens `/tally-prompt/<txn>`; an answered one says "Already answered".
- Split it opens the quick split: the group I last split at this merchant first (then the ones I use most), everyone evenly, the amount filled in,
  one tap, "Split with Roommates. Your share $14.06" with Undo. "Split it another way" opens the full split screen.
- No records `no` for the merchant (three and the server stops asking there).
- Review answers can now open a screen (`ReviewAnswer.interactive`). The launch-time notification prompt is gone (asked in context in Phase 3).
- Goldens: the card at 320 and 430 in light and dark, and the quick split; largest text with Reduce Motion at 320.
### Phase 3: the native action
- "Log Apple Card purchase" (`LogApplePurchaseIntent`, in `ios/Runner/LogExpenseIntent.swift` so the Xcode project file doesn't change): Merchant,
  Amount, Name; runs in the background; listed under Tick in Shortcuts via the existing `AppShortcutsProvider`.
- It posts to `/ingest/device` with this phone's credential (Keychain, after first unlock, this device only). When Tick asks, it shows a local
  notification only if notifications are already allowed; the notification uses the app plugin's keys, so a tap routes `tally:<txn>` like any other.
- Signed out, offline or refused: the purchase goes to a Keychain queue (max 500) with the time it was bought. The next action run, and every
  launch or resume of the app (`CaptureService.sync`, sent as the signed-in me to `/ingest/me`), send it; an item leaves the queue only after
  Tick confirms, and Tick treats a resend as the same purchase. A 422 (unreadable) leaves the queue; Tick's ingest log keeps what came in.
- The app mints the credential when signed in (`/ingest/device-token`) and deletes it from the Keychain on sign-out.
- Profile > Banks and cards > **Apple Card capture**: status line, three steps, Open Shortcuts, "Turn on notifications" (asked once, here only),
  a link to the statement import, and a note that the URL Shortcut still works. docs/SHORTCUTS_SETUP.md leads with this and marks the URL method fallback.
- `flutter build ios --release --no-codesign` builds.
### Phase 4: one-command installs
- `tools/install_phones.sh` (documented in NEXT.md). Tested here: the team insert on a clean copy (3 lines, right places, never the test target),
  the reset path in a throwaway repo (6 lines → reset → 3 → restored, git clean), a dry run against the real devices (Sanjana's phone skipped
  with a line), and that no `.env` value is printed. A real install wasn't run from here; it changes the phones.
### Finish
Review fixes: a notification tap that opens Tick from closed now reaches that purchase (it was dropped); a purchase split another way stops
asking; one past split of a kind is no longer enough to ask on category alone (two are); filler words ("The", "SQ", "Inc") no longer make the
merchant key. Checks: analyze clean · flutter test 731 · pytest 566 · contrast 28/28 · Ask eval 60/60 · secret scan clean ·
`flutter build ios --release --no-codesign` builds. The SQL suites run in CI (`migrations` job); `run_rls_tests.py` runs against the project after
`supabase db push --remote`.
Known limits: two identical Apple Card purchases at the same place within 10 minutes count as one (true of the URL path before too); signing out
removes the phone credential from the Keychain but doesn't revoke it server-side (it can only add purchases to that account).
