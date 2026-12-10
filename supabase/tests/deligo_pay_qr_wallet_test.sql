-- Rollback-only integration test for DeliGo Pay QR wallet transfers.
-- Uses two existing auth identities, temporarily seeds an in-transaction balance,
-- checks atomic balances, ledger pair and idempotent retry, then rolls everything back.

begin;
do $$
declare
  v_owner uuid;
  v_payer uuid;
  v_owner_wallet payments.wallet_accounts%rowtype;
  v_payer_wallet payments.wallet_accounts%rowtype;
  v_created jsonb;
  v_paid jsonb;
  v_retry jsonb;
  v_token text;
  v_key text := 'deligopay-rollback-' || gen_random_uuid()::text;
  v_ledger_count integer;
  v_group_count integer;
begin
  select canonical_id into v_owner
  from (
    select distinct core.resolve_canonical_user_id(id) as canonical_id
    from auth.users where deleted_at is null
  ) u order by canonical_id limit 1;

  select canonical_id into v_payer
  from (
    select distinct core.resolve_canonical_user_id(id) as canonical_id
    from auth.users where deleted_at is null
  ) u where canonical_id <> v_owner order by canonical_id limit 1;

  if v_owner is null or v_payer is null then
    raise exception 'test_requires_two_distinct_users';
  end if;

  perform set_config('request.jwt.claim.sub',v_owner::text,true);
  perform public.deligo_pay_get_wallet_summary();
  v_created := public.deligo_pay_create_qr('merchant','Rollback integration test',null);
  v_token := v_created->>'token';
  v_owner_wallet := payments.ensure_global_user_wallet_internal(v_owner,'MZN');

  perform set_config('request.jwt.claim.sub',v_payer::text,true);
  perform public.deligo_pay_get_wallet_summary();
  v_payer_wallet := payments.ensure_global_user_wallet_internal(v_payer,'MZN');

  -- Temporary test balance exists only inside this transaction and is rolled back below.
  update payments.wallet_accounts set available_balance_minor=10000 where id=v_payer_wallet.id;
  update payments.wallet_accounts set available_balance_minor=0 where id=v_owner_wallet.id;

  v_paid := public.deligo_pay_pay_qr(v_token,1000,v_key);
  if v_paid->>'ok' <> 'true' or v_paid->>'status' <> 'settled' then
    raise exception 'test_payment_not_settled: %',v_paid;
  end if;
  if (v_paid->>'sender_balance_minor')::bigint <> 9000
     or (v_paid->>'recipient_balance_minor')::bigint <> 1000 then
    raise exception 'test_balances_not_updated_atomically: %',v_paid;
  end if;

  v_retry := public.deligo_pay_pay_qr(v_token,1000,v_key);
  if v_retry->>'transaction_id' is distinct from v_paid->>'transaction_id' then
    raise exception 'test_idempotency_retry_created_duplicate';
  end if;

  select count(*) into v_ledger_count
  from payments.wallet_ledger_entries
  where payment_transaction_id=(v_paid->>'transaction_id')::uuid;

  select count(*) into v_group_count
  from payments.financial_event_groups
  where reference_id=(v_paid->>'transaction_id');

  if v_ledger_count <> 2 or v_group_count <> 1 then
    raise exception 'test_ledger_not_balanced: ledger %, groups %',v_ledger_count,v_group_count;
  end if;
end;
$$;
rollback;
