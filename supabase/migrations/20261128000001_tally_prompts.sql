-- "Was this for Tally?" after an Apple Card purchase. The server decides in code whether to ask; the app reads the prompts and answers through the API.
create table if not exists public.tally_prompts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  txn_id uuid not null references public.transactions(id) on delete cascade,
  merchant_key text not null check (char_length(merchant_key) <= 60),
  merchant text check (merchant is null or char_length(merchant) <= 120),
  amount_cents bigint not null check (amount_cents > 0),
  prompt text not null check (char_length(prompt) between 1 and 160),
  suggest_group uuid references public.tally_groups(id) on delete set null,
  status text not null default 'pending' check (status in ('pending','yes','no','dismissed')),
  created_at timestamptz not null default now(),
  answered_at timestamptz,
  unique (txn_id)
);
create index if not exists tally_prompts_user_idx on public.tally_prompts (user_id, status, created_at desc);
create index if not exists tally_prompts_no_idx on public.tally_prompts (user_id, merchant_key) where status = 'no';
alter table public.tally_prompts enable row level security;
alter table public.tally_prompts force row level security;
create policy tally_prompts_read on public.tally_prompts for select to authenticated using (user_id = auth.uid());
revoke all on public.tally_prompts from anon;
revoke insert, update, delete, truncate on public.tally_prompts from authenticated;

-- A per-phone capture credential for the Shortcuts action, minted by the signed-in app and kept in the Keychain. Same table, own scope.
alter table public.ingest_tokens drop constraint if exists ingest_tokens_scope_check;
alter table public.ingest_tokens add constraint ingest_tokens_scope_check check (scope in ('ingest','device'));

-- Everything the ask rule needs, in one round trip. [p_key] is lower-case letters, digits and spaces only (built in code).
create or replace function public.tick_tally_prompt_facts(p_uid uuid, p_key text, p_category uuid)
returns table (merchant_expenses int, merchant_splits int, category_expenses int, no_count int, suggest_group uuid)
language sql stable security invoker set search_path = public as $$
  with mine as (select m.group_id from public.tally_members m where m.member_user_id = p_uid and m.status = 'active'),
  ex as (
    select e.id, e.group_id, e.description, e.spent_on, t.merchant_clean, t.merchant_raw, t.category_id
    from public.tally_expenses e left join public.transactions t on t.id = e.transaction_id
    where e.group_id in (select group_id from mine) and e.deleted_at is null and e.spent_on > current_date - 365
  ),
  hit as (select * from ex where char_length(p_key) >= 3 and (lower(ex.description) like '%' || p_key || '%' or lower(coalesce(ex.merchant_clean, ex.merchant_raw, '')) like '%' || p_key || '%'))
  select
    (select count(*) from ex where char_length(p_key) >= 3 and lower(ex.description) like '%' || p_key || '%')::int,
    (select count(*) from ex where char_length(p_key) >= 3 and lower(coalesce(ex.merchant_clean, ex.merchant_raw, '')) like '%' || p_key || '%')::int,
    (select count(*) from ex where p_category is not null and ex.category_id = p_category)::int,
    (select count(*) from public.tally_prompts p where p.user_id = p_uid and p.merchant_key = p_key and p.status = 'no')::int,
    (select hit.group_id from hit order by hit.spent_on desc limit 1)
$$;
revoke all on function public.tick_tally_prompt_facts(uuid, text, uuid) from public, anon, authenticated;
