-- "Was this for Tally?": prompts are mine to read and nobody's to write from the app; the facts function counts Tally history and No answers.
do $$
declare a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); fails text := ''; t uuid; t2 uuid; g uuid; me uuid; r record; acct uuid;
begin
  insert into auth.users (id, aud, role, email) values (a, 'authenticated', 'authenticated', 'a@test.local'), (b, 'authenticated', 'authenticated', 'b@test.local');
  insert into public.accounts (user_id, name, type) values (a, 'Apple Card', 'credit') returning id into acct;
  insert into public.transactions (user_id, account_id, amount_cents, occurred_at, merchant_raw, merchant_clean) values (a, acct, -4218, now(), 'CHIPOTLE 1234', 'Chipotle') returning id into t;
  insert into public.transactions (user_id, account_id, amount_cents, occurred_at, merchant_raw, merchant_clean) values (a, acct, -3000, now() - interval '20 days', 'CHIPOTLE 99', 'Chipotle') returning id into t2;
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true); set local role authenticated;
  g := public.tally_create_group(jsonb_build_object('name', 'Flat'));
  reset role;
  select id into me from public.tally_members where group_id = g and member_user_id = a;
  insert into public.tally_expenses (group_id, user_id, description, amount_cents, paid_by_member, spent_on, transaction_id, created_by)
    values (g, a, 'Chipotle dinner', 3000, me, current_date - 20, t2, a);
  insert into public.tally_prompts (user_id, txn_id, merchant_key, merchant, amount_cents, prompt, status) values (a, t, 'chipotle', 'Chipotle', 4218, '$42.18 at Chipotle. Split it in Tally?', 'no');
  select * into r from public.tick_tally_prompt_facts(a, 'chipotle', null);
  if r.merchant_expenses <> 1 or r.merchant_splits <> 1 or r.no_count <> 1 or r.suggest_group is distinct from g then
    fails := fails || format('facts: %s %s %s %s; ', r.merchant_expenses, r.merchant_splits, r.no_count, r.suggest_group); end if;
  select * into r from public.tick_tally_prompt_facts(b, 'chipotle', null);
  if r.merchant_expenses + r.merchant_splits + r.no_count <> 0 then fails := fails || 'facts leak across people; '; end if;
  select * into r from public.tick_tally_prompt_facts(a, 'ch', null);
  if r.merchant_expenses <> 0 then fails := fails || 'a 2-letter key matched; '; end if;
  begin insert into public.tally_prompts (user_id, txn_id, merchant_key, amount_cents, prompt) values (a, t, 'x', 1, 'again'); fails := fails || 'two prompts for one purchase; ';
  exception when unique_violation then null; end;
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true); set local role authenticated;
  if (select count(*) from public.tally_prompts) <> 1 then fails := fails || 'A cannot read own prompt; '; end if;
  begin update public.tally_prompts set status = 'yes'; fails := fails || 'app answered directly; ';
  exception when insufficient_privilege then null; end;
  begin perform public.tick_tally_prompt_facts(a, 'chipotle', null); fails := fails || 'app can call the facts function; ';
  exception when insufficient_privilege then null; end;
  begin insert into public.ingest_tokens (user_id, token_hash, last4, scope) values (a, 'h', 'abcd', 'device'); fails := fails || 'app minted a device credential; ';
  exception when insufficient_privilege then null; end;
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  if (select count(*) from public.tally_prompts) <> 0 then fails := fails || 'B reads A prompts; '; end if;
  reset role;
  begin insert into public.ingest_tokens (user_id, token_hash, last4, scope) values (a, 'h2', 'abcd', 'other'); fails := fails || 'unknown token scope; ';
  exception when check_violation then null; end;
  if fails <> '' then raise exception 'TALLY_PROMPT_TESTS_FAILED: %', fails; end if;
  raise exception 'TALLY_PROMPT_TESTS_PASSED';
end $$;
