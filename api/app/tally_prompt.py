"""Whether to ask "Was this for Tally?" after a purchase. Rules in code, one database round trip for the facts, no model call.
Called from the shared ingest core for the URL path and the native Shortcuts action alike."""
from __future__ import annotations

import re
from dataclasses import dataclass

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel, ConfigDict, Field

from .auth import current_user, user_limiter
from .db import rest

router = APIRouter()

MIN_CENTS = 1500                       # below $15 a dinner or a grocery run isn't worth a question unless I've split there before
NO_LIMIT = 3                           # three No answers at a merchant and Tick stops asking there
SHAREABLE = {"Restaurants", "Groceries", "Travel", "Fun", "Food delivery", "Entertainment", "Rideshare"}
NEVER = {"Rent", "Subscriptions", "Transfer", "Loan payment", "Fees and interest", "Utilities", "Phone and internet", "Income", "Software", "Health"}
_GAS = re.compile(r"\b(shell|exxon|mobil|chevron|bp|sunoco|citgo|speedway|valero|marathon|gulf|arco|wawa|7-eleven|fuel|gas station|gasoline)\b", re.I)

_FILLER = {"the", "and", "of", "at", "inc", "llc", "co", "corp", "store", "shop", "sq", "tst", "pos", "www", "com"}      # "The Home Depot" is "home depot"
CATEGORY_HISTORY = 2               # two splits of this kind before, not one, before a category alone is reason to ask

@dataclass
class Facts:
    merchant_expenses: int = 0        # Tally expenses whose description names this merchant
    merchant_splits: int = 0          # transactions at this merchant I split in Tally
    category_expenses: int = 0        # Tally expenses on purchases in this category
    no_count: int = 0                 # times I said No at this merchant
    suggest_group: str | None = None  # the group I split here most recently

def merchant_key(merchant: str) -> str:
    """"TRADER JOE'S #552" and "Trader Joe's" are one merchant: lower-case letters only, the first two words of more than one letter."""
    words = [w for w in re.sub(r"[^a-z]+", " ", (merchant or "").lower().replace("'", "")).split() if len(w) > 1 and w not in _FILLER]
    return " ".join(words[:2])[:40]

def should_ask(*, amount_cents: int, category: str | None, merchant: str, facts: Facts, inserted: bool, flow: str | None = None) -> tuple[bool, str]:
    """(ask, why). Only a new spend; never the categories I don't split; never after three No; then history first, else category and size."""
    if not inserted:
        return False, "duplicate"
    if amount_cents >= 0:
        return False, "not a purchase"
    if flow in ("transfer", "settlement", "reimbursement"):
        return False, "transfer"
    if category in NEVER or _GAS.search(merchant or ""):
        return False, "never split"
    if facts.no_count >= NO_LIMIT:
        return False, "said no"
    if facts.merchant_expenses or facts.merchant_splits:
        return True, "split here before"
    if facts.category_expenses >= CATEGORY_HISTORY and -amount_cents >= MIN_CENTS:
        return True, "split this kind before"
    if category in SHAREABLE and -amount_cents >= MIN_CENTS:
        return True, "shareable"
    return False, "not shareable"

def prompt_text(merchant: str, amount_cents: int) -> str:
    cents = abs(amount_cents)
    money = f"${cents // 100:,}" if cents % 100 == 0 else f"${cents / 100:,.2f}"
    name = (merchant or "this purchase").strip()[:60]
    return f"{money} at {name}. Split it in Tally?"

def facts_for(user_id: str, key: str, category_id: str | None) -> Facts:
    try:
        r = rest().rpc("tick_tally_prompt_facts", {"p_uid": user_id, "p_key": key, "p_category": category_id})
        row = (r or [{}])[0] if isinstance(r, list) else (r or {})
        return Facts(int(row.get("merchant_expenses") or 0), int(row.get("merchant_splits") or 0), int(row.get("category_expenses") or 0),
                     int(row.get("no_count") or 0), row.get("suggest_group"))
    except Exception:
        return Facts()          # a question is never worth failing a capture

def decide(user_id: str, *, txn_id: str | None, inserted: bool, amount_cents: int, merchant: str, category: str | None, category_id: str | None,
           flow: str | None = None) -> dict:
    """The /ingest answer. Records a pending prompt when it asks. Cheap paths (duplicate, refund, never-split) make no database call."""
    no = {"ask_tally": False, "prompt": None, "txn_id": None}
    if not txn_id:
        return no
    quick, _ = should_ask(amount_cents=amount_cents, category=category, merchant=merchant, facts=Facts(merchant_splits=1), inserted=inserted, flow=flow)
    if not quick:
        return no
    key = merchant_key(merchant)
    f = facts_for(user_id, key, category_id)
    ask, _ = should_ask(amount_cents=amount_cents, category=category, merchant=merchant, facts=f, inserted=inserted, flow=flow)
    if not ask:
        return no
    text = prompt_text(merchant, amount_cents)
    try:
        rest().insert("tally_prompts", {"user_id": user_id, "txn_id": txn_id, "merchant_key": key or "-", "merchant": (merchant or "")[:120], "amount_cents": abs(amount_cents),
                                        "prompt": text, "suggest_group": f.suggest_group, "status": "pending"}, upsert_on="txn_id", ignore_duplicates=True, returning=False)
    except Exception:
        return no
    return {"ask_tally": True, "prompt": text, "txn_id": txn_id}

class AnswerBody(BaseModel):
    model_config = ConfigDict(extra="forbid")
    answer: str = Field(pattern="^(yes|no|dismiss)$")

@router.post("/tally/prompts/{txn_id}/answer")
def answer(txn_id: str, body: AnswerBody, user_id: str = Depends(current_user)):
    """Yes (split it), No (teaches the merchant: three and Tick stops asking there), or dismiss (moved to review, not a No)."""
    user_limiter.check(f"tally-prompt:{user_id}", 60, 60)
    if not re.fullmatch(r"[0-9a-f-]{36}", txn_id):
        raise HTTPException(404, "not found")
    rows = rest().select("tally_prompts", user_id=f"eq.{user_id}", txn_id=f"eq.{txn_id}", select="id,status")
    if not rows:
        raise HTTPException(404, "not found")
    status = {"yes": "yes", "no": "no", "dismiss": "dismissed"}[body.answer]
    rest().update("tally_prompts", {"id": rows[0]["id"], "user_id": user_id}, {"status": status, "answered_at": "now()"})
    return {"saved": True}
