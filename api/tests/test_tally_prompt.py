""""Was this for Tally?": the ask rules (including every false case), one round trip for facts, the response on both capture paths,
dedupe between the URL Shortcut and the native action, and answers that teach the merchant."""
import hashlib
import time
from datetime import datetime, timedelta, timezone

import pytest
from fastapi.testclient import TestClient

from app import ingest as I, tally_prompt as TP
from app.auth import _cache, current_user
from app.main import app
from app.reconcile import Txn
from tests.fakerest import FakeRest

U = "11111111-1111-1111-1111-111111111111"
F = TP.Facts

def ask(cents=-4218, cat="Restaurants", merchant="Chipotle", facts=None, inserted=True, flow=None):
    return TP.should_ask(amount_cents=cents, category=cat, merchant=merchant, facts=facts or F(), inserted=inserted, flow=flow)

def test_asks_for_shareable_purchases():
    assert ask() == (True, "shareable")
    assert ask(cents=-1500, cat="Groceries") == (True, "shareable")
    assert ask(cents=-600, cat="Coffee", merchant="Blue Bottle", facts=F(merchant_splits=2)) == (True, "split here before")      # small, but split here before
    assert ask(cents=-900, cat="Shopping", merchant="Target", facts=F(merchant_expenses=1)) == (True, "split here before")
    assert ask(cents=-3000, cat="Shopping", facts=F(category_expenses=2)) == (True, "split this kind before")

@pytest.mark.parametrize("kw,why", [
    ({"inserted": False}, "duplicate"),
    ({"cents": 4218}, "not a purchase"),
    ({"flow": "transfer"}, "transfer"),
    ({"cat": "Rent"}, "never split"),
    ({"cat": "Subscriptions", "merchant": "Netflix"}, "never split"),
    ({"cat": "Transfer"}, "never split"),
    ({"cat": "Travel", "merchant": "SHELL OIL 57444"}, "never split"),                  # gas, even though travel-ish
    ({"cat": "Rent", "facts": F(merchant_splits=5)}, "never split"),                     # history never overrides a never-split category
    ({"facts": F(no_count=3, merchant_splits=4)}, "said no"),                           # three No at this merchant
    ({"cents": -1499}, "not shareable"),                                                 # under $15 with no history
    ({"cat": "Shopping"}, "not shareable"),
    ({"cat": None}, "not shareable"),
    ({"cat": "Shopping", "facts": F(category_expenses=1)}, "not shareable"),                  # one old split of this kind isn't a pattern
])
def test_does_not_ask(kw, why):
    assert ask(**kw) == (False, why)

def test_merchant_key_and_prompt_text():
    assert TP.merchant_key("TRADER JOE'S #552 ALBANY NY") == "trader joes"
    assert TP.merchant_key("Trader Joe's") == "trader joes"
    assert TP.merchant_key("Chipotle 1234") == "chipotle"
    assert TP.merchant_key("%_'; drop") == "drop"                                         # only letters reach SQL
    assert TP.merchant_key("The Home Depot #4021") == "home depot"
    assert TP.merchant_key("SQ *BLUE BOTTLE") == "blue bottle"
    assert TP.prompt_text("Chipotle", -4218) == "$42.18 at Chipotle. Split it in Tally?"
    assert TP.prompt_text("Sweetgreen", -1200) == "$12 at Sweetgreen. Split it in Tally?"

class Rest(FakeRest):
    def __init__(self, facts=None):
        super().__init__()
        self.facts = facts or {}
        self.calls = 0
    def rpc(self, fn, args):
        if fn == "tick_tally_prompt_facts":
            self.calls += 1
            return [{"merchant_expenses": 0, "merchant_splits": 0, "category_expenses": 0, "no_count": 0, "suggest_group": None, **self.facts}]
        return super().rpc(fn, args)

def test_decide_makes_one_round_trip_and_none_on_cheap_paths(monkeypatch):
    f = Rest({"merchant_splits": 1, "suggest_group": "g1"})
    monkeypatch.setattr(TP, "rest", lambda: f)
    t0 = time.perf_counter()
    got = TP.decide(U, txn_id="t1", inserted=True, amount_cents=-4218, merchant="Chipotle", category="Restaurants", category_id="c")
    assert time.perf_counter() - t0 < 0.3
    assert got == {"ask_tally": True, "prompt": "$42.18 at Chipotle. Split it in Tally?", "txn_id": "t1"} and f.calls == 1
    p = f.rows("tally_prompts")[0]
    assert (p["merchant_key"], p["amount_cents"], p["suggest_group"], p["status"]) == ("chipotle", 4218, "g1", "pending")
    for kw in ({"inserted": False}, {"category": "Rent"}, {"amount_cents": 500}):
        args = {"txn_id": "t2", "inserted": True, "amount_cents": -4218, "merchant": "Chipotle", "category": "Restaurants", "category_id": "c", **kw}
        assert TP.decide(U, **args)["ask_tally"] is False
    assert f.calls == 1                                                                   # duplicate, never-split and refund cost no query
    assert TP.decide(U, txn_id=None, inserted=True, amount_cents=-4218, merchant="X", category="Restaurants", category_id=None)["ask_tally"] is False

def test_a_failing_facts_query_never_fails_the_capture(monkeypatch):
    class Boom(Rest):
        def rpc(self, fn, args): raise RuntimeError("db down")
    monkeypatch.setattr(TP, "rest", lambda: Boom())
    assert TP.decide(U, txn_id="t", inserted=True, amount_cents=-4218, merchant="Chipotle", category="Restaurants", category_id=None)["ask_tally"] is True

# ---------- both capture paths ----------
TOK, DEV = "tk_" + "Q" * 43, "td_" + "D" * 43

@pytest.fixture
def api(monkeypatch):
    f = Rest()
    from app import auth
    for m in (I, TP, auth):
        monkeypatch.setattr(m, "rest", lambda: f)
    _cache.clear()
    f.insert("ingest_tokens", [{"user_id": U, "token_hash": hashlib.sha256(TOK.encode()).hexdigest(), "last4": "QQQQ", "scope": "ingest", "revoked_at": None},
                               {"user_id": U, "token_hash": hashlib.sha256(DEV.encode()).hexdigest(), "last4": "DDDD", "scope": "device", "revoked_at": None}])
    stored: list[Txn] = []
    def persist(uid, a, extra=None):
        if a.kind == "insert":
            t = Txn(id=f"t{len(stored) + 1}", amount_cents=a.fields["amount_cents"], occurred_at=datetime.fromisoformat(str(a.fields["occurred_at"])),
                    merchant_raw=a.fields.get("merchant_raw") or "", merchant_clean=a.fields.get("merchant_clean") or "", sources=a.fields.get("sources") or [])
            stored.append(t)
            return t.id
        return a.txn_id
    monkeypatch.setattr(I.store, "category_maps", lambda uid: ({"Restaurants": "c-rest"}, {"c-rest": "Restaurants"}))
    monkeypatch.setattr(I.store, "learned_rules", lambda uid: {})
    monkeypatch.setattr(I.store, "window", lambda uid, when: list(stored))
    monkeypatch.setattr(I.store, "persist", persist)
    monkeypatch.setattr(I.store, "card_account", lambda uid, card: "acct-apple")
    monkeypatch.setattr(I.ai, "categorize_ai", lambda *a: None)
    monkeypatch.setattr(I, "build_candidate", _cand_with_category(I.build_candidate))
    app.dependency_overrides[current_user] = lambda: U
    yield f, stored, TestClient(app)
    app.dependency_overrides.clear()

def _cand_with_category(orig):
    def build(user_id, source, ref, parsed, now):
        c, tags = orig(user_id, source, ref, parsed, now)
        c.category_id = "c-rest"
        return c, tags
    return build

def test_url_path_still_works_and_now_says_when_to_ask(api):
    f, stored, c = api
    r = c.post("/ingest", json={"source": "applepay", "merchant": "Chipotle", "amount": "$42.18", "card": "Apple Card"}, headers={"X-Tick-Token": TOK})
    assert r.status_code == 200 and r.json() == {"ok": True, "status": "received", "ask_tally": True, "prompt": "$42.18 at Chipotle. Split it in Tally?", "txn_id": "t1"}

def test_native_and_url_paths_count_one_purchase_once(api):
    f, stored, c = api
    n = c.post("/ingest/device", json={"merchant": "Chipotle", "amount": "42.18", "name": "Apple Card"}, headers={"X-Tick-Device": DEV}).json()
    u = c.post("/ingest", json={"source": "applepay", "merchant": "Chipotle", "amount": "$42.18", "card": "Apple Card"}, headers={"X-Tick-Token": TOK}).json()
    assert len(stored) == 1 and n["ask_tally"] is True and u["ask_tally"] is False        # the second delivery is the same purchase: no second ask
    assert len(f.rows("tally_prompts")) == 1

def test_a_purchase_queued_offline_and_sent_later_is_still_one_purchase(api):
    f, stored, c = api
    bought = datetime.now(timezone.utc) - timedelta(hours=20)
    c.post("/ingest", json={"source": "applepay", "merchant": "Chipotle", "amount": "42.18"}, headers={"X-Tick-Token": TOK})
    stored[0].occurred_at = bought                                                         # the URL path caught it at purchase time
    for s in stored[0].sources:
        s["at"] = bought.isoformat()
    j = c.post("/ingest/me", json={"merchant": "Chipotle", "amount": "42.18", "name": "Apple Card", "occurred_at": (bought + timedelta(seconds=40)).isoformat()}).json()
    assert len(stored) == 1 and j["ask_tally"] is False
    j = c.post("/ingest/me", json={"merchant": "Chipotle", "amount": "42.18", "occurred_at": (bought + timedelta(seconds=40)).isoformat()}).json()
    assert len(stored) == 1                                                                # and sending the queue twice changes nothing

def test_device_credential_is_its_own_scope(api):
    f, stored, c = api
    assert c.post("/ingest/device", json={"merchant": "X", "amount": "1"}, headers={"X-Tick-Device": TOK}).status_code == 401      # a URL token isn't a device credential
    assert c.post("/ingest", json={"source": "applepay", "merchant": "X", "amount": "1"}, headers={"X-Tick-Token": DEV}).status_code == 401
    assert c.post("/ingest/device", json={"merchant": "X", "amount": "1", "extra": 1}, headers={"X-Tick-Device": DEV}).status_code == 422
    new = c.post("/ingest/device-token").json()["token"]
    assert new.startswith("td_")
    old = [t for t in f.rows("ingest_tokens") if t["last4"] == "DDDD"][0]
    url = [t for t in f.rows("ingest_tokens") if t["last4"] == "QQQQ"][0]
    assert old.get("revoked_at") and not url.get("revoked_at")                             # minting a phone credential leaves the URL token alone

def test_answers_teach_the_merchant(api):
    f, stored, c = api
    c.post("/ingest/device", json={"merchant": "Chipotle", "amount": "42.18"}, headers={"X-Tick-Device": DEV})
    assert c.post("/tally/prompts/t1/answer", json={"answer": "no"}).status_code == 404     # not a uuid
    tid = "aaaaaaaa-0000-0000-0000-000000000001"
    f.rows("tally_prompts")[0]["txn_id"] = tid
    assert c.post(f"/tally/prompts/{tid}/answer", json={"answer": "no"}).json() == {"saved": True}
    assert f.rows("tally_prompts")[0]["status"] == "no"
    assert c.post(f"/tally/prompts/{tid}/answer", json={"answer": "maybe"}).status_code == 422
    assert c.post("/tally/prompts/aaaaaaaa-0000-0000-0000-000000000009/answer", json={"answer": "yes"}).status_code == 404

def test_last_purchase_for_the_setup_screen(api):
    f, stored, c = api
    assert c.get("/ingest/last").json() == {"last": None}
    f.insert("ingest_logs", {"user_id": U, "source": "applepay", "status": "ok", "transaction_id": "tx", "created_at": "2026-11-28T15:00:00+00:00"})
    f.insert("transactions", {"id": "tx", "user_id": U, "amount_cents": -1240, "merchant_clean": "Sweetgreen"})
    assert c.get("/ingest/last").json() == {"last": {"at": "2026-11-28T15:00:00+00:00", "cents": 1240, "merchant": "Sweetgreen"}}

@pytest.mark.parametrize("amount,cents", [("$42.18", -4218), ("42.18", -4218), ("$1,234.56", -123456), ("1,234", -123400), (" $7 ", -700), ("-$5.00", 500)])
def test_native_amounts_map_to_cents_spend_negative(api, amount, cents):
    f, stored, c = api
    assert c.post("/ingest/device", json={"merchant": f"Shop {amount}", "amount": amount, "name": "Apple Card"}, headers={"X-Tick-Device": DEV}).status_code == 200
    assert stored[-1].amount_cents == cents                                                 # a purchase is money out; a return on the card is money back

@pytest.mark.parametrize("amount", ["", "abc", "$", "1e13"])
def test_native_amounts_that_are_not_money(api, amount):
    f, stored, c = api
    r = c.post("/ingest/device", json={"merchant": "Shop", "amount": amount}, headers={"X-Tick-Device": DEV})
    assert r.status_code in (200, 422) and not stored                                      # nothing stored; the log keeps what came in

def test_name_says_which_card_and_defaults_to_apple_card(api, monkeypatch):
    f, stored, c = api
    seen = []
    monkeypatch.setattr(I.store, "card_account", lambda uid, card: seen.append(card) or "acct")
    c.post("/ingest/device", json={"merchant": "A", "amount": "1"}, headers={"X-Tick-Device": DEV})
    c.post("/ingest/device", json={"merchant": "B", "amount": "2", "name": "Apple Card"}, headers={"X-Tick-Device": DEV})
    c.post("/ingest/device", json={"merchant": "C", "amount": "3", "name": "Prithvi"}, headers={"X-Tick-Device": DEV})
    assert seen == ["Apple Card", "Apple Card", "Apple Card"]
