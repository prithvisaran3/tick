"""POST /ingest: source-agnostic capture endpoint (Shortcuts SMS + Apple Pay today; receipt photos and quick add share the core)."""
from __future__ import annotations

import hashlib
import threading
from collections import defaultdict
from datetime import datetime, timedelta, timezone

from fastapi import APIRouter, Depends, Header, HTTPException
from pydantic import BaseModel, ConfigDict, Field

from . import ai, store
from . import tally_prompt as TP
from .auth import current_user, ingest_limiter, user_for_device_token, user_for_tick_token
from .db import rest
from .merchants import categorize, clean_merchant, looks_business
from .parsers import ParsedAlert, parse_alert, parse_applepay
from .reconcile import REVIEW_THRESHOLD, Candidate, plan

router = APIRouter()

class IngestBody(BaseModel):
    model_config = ConfigDict(extra="forbid")
    source: str = Field(pattern="^(sms|applepay)$")
    text: str | None = Field(default=None, max_length=2000)
    merchant: str | None = Field(default=None, max_length=200)
    amount: float | str | None = None
    card: str | None = Field(default=None, max_length=80)

def build_candidate(user_id: str, source: str, ref: str, parsed: ParsedAlert, now: datetime) -> tuple[Candidate, list[str]]:
    name_to_id, _ = store.category_maps(user_id)
    rules = store.learned_rules(user_id)
    clean = clean_merchant(parsed.merchant_raw)
    cat_name, how = categorize(clean or parsed.merchant_raw, rules)
    if how == "none" and clean and parsed.amount_cents < 0:
        ai_res = ai.categorize_ai(user_id, clean, list(name_to_id))
        if ai_res:
            clean, cat_name = ai_res[0] or clean, ai_res[1]
    refund = parsed.amount_cents > 0 and source == "applepay"        # Wallet money back on a card is a refund, never income
    if parsed.amount_cents > 0 and not refund:
        cat_name = "Income"
    tags = ["business"] if parsed.amount_cents < 0 and looks_business(clean or parsed.merchant_raw) else (["refund"] if refund else [])
    cand = Candidate(source=source, ref=ref, amount_cents=parsed.amount_cents, occurred_at=now, merchant_raw=parsed.merchant_raw, merchant_clean=clean,
                     card_last4=parsed.card_last4, status="posted", confidence=parsed.confidence, category_id=name_to_id.get(cat_name))
    return cand, tags

def applepay_ref(merchant: str, amount_cents: int) -> str:
    """One Wallet purchase has one ref whichever way it arrives (the URL Shortcut or the native action), so the second delivery is the
    same purchase, not a new one. Built from what both paths carry: the merchant as Wallet named it and the amount in cents."""
    return hashlib.sha256(f"applepay|{(merchant or '').strip().lower()}|{amount_cents}".encode()).hexdigest()[:20]

def capture(user_id: str, *, source: str, rate_key: str, text: str | None = None, merchant: str | None = None, amount=None, card: str | None = None,
            idempotency_key: str = "", occurred_at: datetime | None = None, log_payload: dict | None = None) -> dict:
    """The shared core of every capture path: parse, dedupe and reconcile, store, then decide whether to ask "Was this for Tally?".
    [occurred_at]: when the purchase happened, for a delivery that was queued on the phone; otherwise now."""
    ingest_limiter.check(rate_key)
    now = datetime.now(timezone.utc)
    when = now if occurred_at is None else max(now - timedelta(days=30), min(occurred_at.astimezone(timezone.utc), now + timedelta(minutes=5)))
    log = rest().insert("ingest_logs", {"user_id": user_id, "source": source, "payload": log_payload or {}, "status": "received"})[0]
    quiet = {"ok": True, "status": "received", "ask_tally": False, "prompt": None, "txn_id": None}
    try:
        if source == "sms":
            if not text:
                raise HTTPException(422, "text required")
            ref = idempotency_key or hashlib.sha256(text.encode()).hexdigest()[:20]
            parsed = parse_alert(text)
            if parsed is None or parsed.confidence < REVIEW_THRESHOLD:
                better = ai.parse_alert_ai(user_id, text)
                if better and (parsed is None or better.confidence > parsed.confidence):
                    parsed = better
        else:
            if merchant is None or amount is None:
                raise HTTPException(422, "merchant and amount required")
            parsed = parse_applepay(merchant, amount, card)
            ref = idempotency_key or (applepay_ref(merchant, parsed.amount_cents) if parsed else "")
        if parsed is None:
            rest().update("ingest_logs", {"id": log["id"]}, {"status": "ignored", "result": {"reason": "not a transaction"}})
            return quiet
        if abs(parsed.amount_cents) > 10_000_000:                     # $100k: never a coffee alert
            raise HTTPException(422, "amount out of range")
        cand, tags = build_candidate(user_id, source, ref, parsed, when)
        if source == "applepay" and card:
            # Wallet names the card: "Apple Card" purchases land on the Apple Card account (it is never on Plaid).
            cand.account_id = store.card_account(user_id, card)
        _, id_to_name = store.category_maps(user_id)
        with store.user_lock(user_id):
            actions = plan(cand, store.window(user_id, when), category_names=id_to_name)
            action = actions[0]
            tid = None
            for a in actions:
                extra = {"tags": tags} if a.kind == "insert" and tags else None
                tid = store.persist(user_id, a, extra) or tid
        res = {"action": action.kind, "reason": action.reason, "confidence": cand.confidence, "needs_review": cand.confidence < REVIEW_THRESHOLD and action.kind == "insert"}
        ask = quiet
        if source == "applepay":
            ask = {**quiet, **TP.decide(user_id, txn_id=tid, inserted=action.kind == "insert", amount_cents=cand.amount_cents, merchant=cand.merchant_clean or cand.merchant_raw,
                                         category=id_to_name.get(cand.category_id or ""), category_id=cand.category_id, flow=getattr(cand, "flow", None))}
        rest().update("ingest_logs", {"id": log["id"]}, {"status": "ok", "result": {**res, "ask_tally": ask["ask_tally"]}, "transaction_id": tid})
        # Write-only: a duplicate and a purchase Tick doesn't ask about answer the same, so the response never says whether it matched one.
        return ask
    except HTTPException:
        rest().update("ingest_logs", {"id": log["id"]}, {"status": "error", "result": {"reason": "bad request"}})
        raise
    except Exception:
        rest().update("ingest_logs", {"id": log["id"]}, {"status": "error", "result": {"reason": "server error"}})
        raise HTTPException(500, "That didn't go through. Try again, nothing was lost.")

@router.post("/ingest")
def ingest(body: IngestBody, who: tuple[str, str] = Depends(user_for_tick_token), idempotency_key: str = Header(default="")):
    """The URL Shortcut (and SMS alerts). Kept working as the fallback; old Shortcuts ignore the extra response fields."""
    user_id, token_hash = who
    return capture(user_id, source=body.source, rate_key=token_hash, text=body.text, merchant=body.merchant, amount=body.amount, card=body.card,
                   idempotency_key=idempotency_key, log_payload=body.model_dump(exclude_none=True))

class NativeBody(BaseModel):
    """What the Wallet trigger hands the "Log Apple Card purchase" action."""
    model_config = ConfigDict(extra="forbid")
    merchant: str = Field(min_length=1, max_length=200)
    amount: str = Field(min_length=1, max_length=40)
    name: str | None = Field(default=None, max_length=80)
    occurred_at: datetime | None = None          # set when the phone queued it offline

def _native(user_id: str, body: NativeBody, rate_key: str) -> dict:
    card = body.name if body.name and "card" in body.name.lower() else "Apple Card"          # this action is for Apple Card
    return capture(user_id, source="applepay", rate_key=rate_key, merchant=body.merchant, amount=body.amount, card=card,
                   occurred_at=body.occurred_at, log_payload={"via": "native", **body.model_dump(mode="json", exclude_none=True)})

@router.post("/ingest/device")
def ingest_device(body: NativeBody, who: tuple[str, str] = Depends(user_for_device_token)):
    """The native Shortcuts action, running in the background with this phone's capture credential."""
    user_id, token_hash = who
    return _native(user_id, body, token_hash)

@router.post("/ingest/me")
def ingest_me(body: NativeBody, user_id: str = Depends(current_user)):
    """The same, from the signed-in app: purchases the action had to queue (offline or no credential) are sent from here on the next launch."""
    return _native(user_id, body, f"me:{user_id}")

@router.post("/ingest/device-token")
def device_token(user_id: str = Depends(current_user)):
    """Mint this phone's capture credential for the Shortcuts action. One live device credential per person: a new one revokes the old.
    The URL Shortcut's token (scope ingest) is untouched. Shown once; only a hash is stored."""
    import base64, secrets
    from .auth import forget_tokens, hash_token, user_limiter
    user_limiter.check(f"device-token:{user_id}", 5, 60)
    rest().update("ingest_tokens", {"user_id": user_id, "scope": "device"}, {"revoked_at": "now()"}, where={"revoked_at": "is.null"})
    forget_tokens(user_id)
    token = "td_" + base64.urlsafe_b64encode(secrets.token_bytes(32)).decode().rstrip("=")
    rest().insert("ingest_tokens", {"user_id": user_id, "token_hash": hash_token(token), "last4": token[-4:], "label": "This iPhone", "scope": "device"}, returning=False)
    return {"token": token}

@router.get("/ingest/last")
def last_capture(user_id: str = Depends(current_user)):
    """For Profile > Apple Card capture: the last Apple Card purchase Tick received, and when."""
    rows = rest().select("ingest_logs", user_id=f"eq.{user_id}", source="eq.applepay", status="eq.ok", select="created_at,transaction_id", order="created_at.desc", limit="1")
    if not rows or not rows[0].get("transaction_id"):
        return {"last": None}
    t = rest().select("transactions", id=f"eq.{rows[0]['transaction_id']}", user_id=f"eq.{user_id}", select="amount_cents,merchant_clean,merchant_raw")
    if not t:
        return {"last": None}
    return {"last": {"at": rows[0]["created_at"], "cents": abs(int(t[0]["amount_cents"])), "merchant": t[0].get("merchant_clean") or t[0].get("merchant_raw") or ""}}
