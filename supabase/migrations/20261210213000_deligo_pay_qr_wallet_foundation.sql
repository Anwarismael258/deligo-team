-- DeliGo Pay QR wallet foundation; staging implementation 2026-12-10.
create table if not exists payments.qr_payment_codes (
 id uuid primary key default gen_random_uuid(),
 owner_user_id uuid not null references auth.users(id) on delete restrict,
 wallet_account_id uuid not null references payments.wallet_accounts(id) on delete restrict,
 app_id uuid not null references core.apps(id) on delete restrict,
 token_hash text not null unique,
 qr_type text not null check (qr_type in ('personal','merchant')),
 label text,
 status text not null default 'active' check (status in ('active','revoked','expired')),
 expires_at timestamptz,
 created_at timestamptz not null default now(),
 revoked_at timestamptz,
 metadata jsonb not null default '{}'::jsonb
);
create index if not exists idx_deligo_pay_qr_owner_active on payments.qr_payment_codes(owner_user_id,created_at desc) where status='active';
alter table payments.qr_payment_codes enable row level security;
revoke all on payments.qr_payment_codes from public,anon,authenticated;;
CREATE OR REPLACE FUNCTION payments.ensure_deligo_pay_membership(p_user_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'payments', 'core', 'public', 'pg_temp'
AS $function$
declare
  v_app_id uuid;
  v_status text;
  v_user_id uuid;
begin
  v_user_id := core.resolve_canonical_user_id(p_user_id);
  select id into v_app_id from core.apps
  where slug = 'deligo_pay' and is_active = true;
  if v_app_id is null then raise exception 'deligo_pay_app_unavailable'; end if;

  insert into core.user_app_memberships(
    user_id, app_id, membership_status, metadata
  ) values (
    v_user_id, v_app_id, 'active',
    jsonb_build_object('source','deligo_pay','created_by','deligo_pay_wallet_api')
  )
  on conflict (user_id, app_id) do nothing;

  select membership_status into v_status
  from core.user_app_memberships
  where user_id = v_user_id and app_id = v_app_id;

  if v_status is distinct from 'active' then
    raise exception 'deligo_pay_membership_not_active';
  end if;
  return v_app_id;
end;
$function$

;
CREATE OR REPLACE FUNCTION payments.ensure_global_user_wallet_internal(p_user_id uuid, p_currency text DEFAULT 'MZN'::text)
 RETURNS payments.wallet_accounts
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'payments', 'core', 'public', 'pg_temp'
AS $function$
declare
  v_canonical_user_id uuid;
  v_currency char(3) := upper(coalesce(nullif(trim(p_currency), ''), 'MZN'))::char(3);
  v_wallet payments.wallet_accounts%rowtype;
begin
  if p_user_id is null then raise exception 'wallet_identity_required'; end if;
  v_canonical_user_id := core.resolve_canonical_user_id(p_user_id);

  select * into v_wallet
  from payments.wallet_accounts
  where owner_user_id = v_canonical_user_id
    and app_id is null
    and account_type = 'user'
    and currency_code = v_currency
    and status = 'active'
  order by created_at
  limit 1
  for update;

  if v_wallet.id is null then
    insert into payments.wallet_accounts(
      owner_user_id, app_id, account_code, account_type, currency_code,
      available_balance_minor, pending_balance_minor, reserved_balance_minor,
      status, metadata
    ) values (
      v_canonical_user_id, null,
      'global:user:' || v_canonical_user_id::text || ':' || v_currency,
      'user', v_currency, 0, 0, 0, 'active',
      jsonb_build_object('identity_scope','shared_phone','created_by','deligo_pay_qr')
    )
    returning * into v_wallet;
  end if;

  return v_wallet;
exception when unique_violation then
  select * into v_wallet
  from payments.wallet_accounts
  where owner_user_id = v_canonical_user_id
    and app_id is null
    and account_type = 'user'
    and currency_code = v_currency
    and status = 'active'
  order by created_at
  limit 1;
  if v_wallet.id is null then raise; end if;
  return v_wallet;
end;
$function$

;
CREATE OR REPLACE FUNCTION public.deligo_pay_create_qr(p_qr_type text DEFAULT 'personal'::text, p_label text DEFAULT NULL::text, p_expires_at timestamp with time zone DEFAULT NULL::timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'payments', 'core', 'extensions', 'pg_temp'
AS $function$
declare
  v_user_id uuid := auth.uid();
  v_canonical_user_id uuid;
  v_app_id uuid;
  v_wallet payments.wallet_accounts%rowtype;
  v_token text;
  v_qr_id uuid;
  v_type text := lower(coalesce(nullif(trim(p_qr_type),''),'personal'));
  v_label text := nullif(left(trim(coalesce(p_label,'')),80),'');
begin
  if v_user_id is null then raise exception 'not_authenticated'; end if;
  if v_type not in ('personal','merchant') then raise exception 'invalid_qr_type'; end if;
  if p_expires_at is not null and p_expires_at <= now() then raise exception 'invalid_qr_expiry'; end if;

  v_canonical_user_id := core.resolve_canonical_user_id(v_user_id);
  v_app_id := payments.ensure_deligo_pay_membership(v_user_id);
  v_wallet := payments.ensure_global_user_wallet_internal(v_user_id,'MZN');
  v_token := encode(extensions.gen_random_bytes(32),'hex');

  insert into payments.qr_payment_codes(
    owner_user_id,wallet_account_id,app_id,token_hash,qr_type,label,expires_at
  ) values (
    v_canonical_user_id,v_wallet.id,v_app_id,
    encode(extensions.digest(v_token,'sha256'),'hex'),
    v_type,v_label,p_expires_at
  ) returning id into v_qr_id;

  return jsonb_build_object(
    'ok',true,
    'qr_id',v_qr_id,
    'qr_type',v_type,
    'label',v_label,
    'token',v_token,
    'currency','MZN',
    'expires_at',p_expires_at,
    'qr_payload','deligopay://pay?token=' || v_token
  );
end;
$function$

;
CREATE OR REPLACE FUNCTION public.deligo_pay_get_wallet_summary()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'payments', 'core', 'pg_temp'
AS $function$
declare
  v_user_id uuid := auth.uid();
  v_wallet payments.wallet_accounts%rowtype;
  v_profile record;
  v_app_id uuid;
begin
  if v_user_id is null then raise exception 'not_authenticated'; end if;
  v_app_id := payments.ensure_deligo_pay_membership(v_user_id);
  v_wallet := payments.ensure_global_user_wallet_internal(v_user_id, 'MZN');

  select display_name, full_name into v_profile
  from core.profiles
  where user_id = core.resolve_canonical_user_id(v_user_id)
  limit 1;

  return jsonb_build_object(
    'ok', true,
    'app', jsonb_build_object('slug','deligo_pay','name','DeliGo Pay'),
    'user', jsonb_build_object(
      'id', core.resolve_canonical_user_id(v_user_id),
      'display_name', coalesce(v_profile.display_name, v_profile.full_name)
    ),
    'wallet', jsonb_build_object(
      'id', v_wallet.id,
      'currency', v_wallet.currency_code,
      'available_balance_minor', v_wallet.available_balance_minor,
      'pending_balance_minor', v_wallet.pending_balance_minor,
      'reserved_balance_minor', v_wallet.reserved_balance_minor,
      'status', v_wallet.status
    )
  );
end;
$function$

;
CREATE OR REPLACE FUNCTION public.deligo_pay_pay_qr(p_token text, p_amount_minor bigint, p_idempotency_key text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'payments', 'core', 'extensions', 'pg_temp'
AS $function$
declare
  v_sender_id uuid := auth.uid();
  v_sender_canonical uuid;
  v_receiver_id uuid;
  v_app_id uuid;
  v_qr payments.qr_payment_codes%rowtype;
  v_sender_wallet payments.wallet_accounts%rowtype;
  v_receiver_wallet payments.wallet_accounts%rowtype;
  v_profile record;
  v_idem payments.idempotency_keys%rowtype;
  v_request_hash text;
  v_tx_id uuid;
  v_event_id uuid;
  v_reference text;
  v_sender_balance bigint;
  v_receiver_balance bigint;
  v_response jsonb;
begin
  if v_sender_id is null then raise exception 'not_authenticated'; end if;
  if p_amount_minor is null or p_amount_minor <= 0 then raise exception 'invalid_amount'; end if;
  if p_idempotency_key is null or length(trim(p_idempotency_key)) < 8
     or length(trim(p_idempotency_key)) > 128 then
    raise exception 'invalid_idempotency_key';
  end if;
  if p_token is null or length(p_token) < 32 or length(p_token) > 128 then
    raise exception 'invalid_qr_token';
  end if;

  v_sender_canonical := core.resolve_canonical_user_id(v_sender_id);
  v_app_id := payments.ensure_deligo_pay_membership(v_sender_id);

  select * into v_qr
  from payments.qr_payment_codes
  where token_hash = encode(extensions.digest(p_token,'sha256'),'hex')
    and status = 'active'
    and (expires_at is null or expires_at > now())
  limit 1
  for share;

  if v_qr.id is null then raise exception 'qr_not_found_or_expired'; end if;
  v_receiver_id := core.resolve_canonical_user_id(v_qr.owner_user_id);
  if v_sender_canonical = v_receiver_id then raise exception 'cannot_pay_yourself'; end if;

  v_sender_wallet := payments.ensure_global_user_wallet_internal(v_sender_id,'MZN');
  v_receiver_wallet := payments.ensure_global_user_wallet_internal(v_receiver_id,'MZN');

  v_request_hash := encode(extensions.digest(
    v_sender_canonical::text || '|' || v_qr.id::text || '|' || p_amount_minor::text,
    'sha256'
  ),'hex');

  insert into payments.idempotency_keys(
    app_id,scope_name,idempotency_key,request_hash,request_payload,status,created_by,locked_at
  ) values (
    v_app_id,'deligo_pay_qr_transfer',trim(p_idempotency_key),v_request_hash,
    jsonb_build_object('qr_id',v_qr.id,'amount_minor',p_amount_minor),
    'in_progress',v_sender_id,now()
  )
  on conflict do nothing;

  select * into v_idem
  from payments.idempotency_keys
  where app_id = v_app_id
    and scope_name = 'deligo_pay_qr_transfer'
    and idempotency_key = trim(p_idempotency_key)
  for update;

  if v_idem.id is null then raise exception 'idempotency_record_unavailable'; end if;
  if v_idem.request_hash is distinct from v_request_hash then
    raise exception 'idempotency_key_reused_with_different_request';
  end if;
  if v_idem.status = 'completed' then return v_idem.response_snapshot; end if;
  if v_idem.status <> 'in_progress' then raise exception 'idempotency_request_not_reusable'; end if;

  -- Lock both global wallets in deterministic order to avoid deadlocks.
  perform id
  from payments.wallet_accounts
  where id in (v_sender_wallet.id,v_receiver_wallet.id)
  order by id
  for update;

  select * into v_sender_wallet from payments.wallet_accounts where id = v_sender_wallet.id;
  select * into v_receiver_wallet from payments.wallet_accounts where id = v_receiver_wallet.id;

  if v_sender_wallet.status <> 'active' or v_receiver_wallet.status <> 'active' then
    raise exception 'wallet_unavailable';
  end if;
  if v_sender_wallet.currency_code <> 'MZN' or v_receiver_wallet.currency_code <> 'MZN' then
    raise exception 'currency_not_supported';
  end if;
  if v_sender_wallet.available_balance_minor < p_amount_minor then
    raise exception 'insufficient_funds';
  end if;

  v_sender_balance := v_sender_wallet.available_balance_minor - p_amount_minor;
  v_receiver_balance := v_receiver_wallet.available_balance_minor + p_amount_minor;

  update payments.wallet_accounts
  set available_balance_minor = v_sender_balance, updated_at = now()
  where id = v_sender_wallet.id;

  update payments.wallet_accounts
  set available_balance_minor = v_receiver_balance, updated_at = now()
  where id = v_receiver_wallet.id;

  v_reference := 'DPQR-' || upper(substr(replace(gen_random_uuid()::text,'-',''),1,16));

  insert into payments.payment_transactions(
    app_id,initiator_user_id,wallet_account_id,transaction_type,status,funds_status,
    amount_minor,fee_minor,provider,reference,method,platform_slug,metadata,settled_at
  ) values (
    v_app_id,v_sender_id,v_sender_wallet.id,'transfer','settled','none',
    p_amount_minor,0,'deligo_pay_internal',v_reference,'qr','deligo_pay',
    jsonb_build_object('qr_id',v_qr.id,'recipient_user_id',v_receiver_id,'channel','deligo_pay_qr'),
    now()
  ) returning id into v_tx_id;

  insert into payments.financial_event_groups(
    app_id,idempotency_key_id,event_code,currency_code,reference_type,reference_id,
    status,expected_debits_minor,expected_credits_minor,metadata,posted_at
  ) values (
    v_app_id,v_idem.id,'deligo_pay_qr_transfer','MZN','payment_transaction',v_tx_id::text,
    'posted',p_amount_minor,p_amount_minor,
    jsonb_build_object('sender_user_id',v_sender_canonical,'receiver_user_id',v_receiver_id,'qr_id',v_qr.id),
    now()
  ) returning id into v_event_id;

  insert into payments.wallet_ledger_entries(
    wallet_account_id,app_id,event_group_id,idempotency_key_id,payment_transaction_id,
    counterparty_wallet_account_id,entry_side,entry_type,currency_code,amount_minor,
    balance_after_minor,reference_type,reference_id,description,metadata
  ) values
  (
    v_sender_wallet.id,v_app_id,v_event_id,v_idem.id,v_tx_id,
    v_receiver_wallet.id,'debit','qr_transfer_debit','MZN',p_amount_minor,
    v_sender_balance,'qr_payment',v_tx_id::text,'Pagamento por QR Code',
    jsonb_build_object('recipient_user_id',v_receiver_id,'qr_id',v_qr.id)
  ),
  (
    v_receiver_wallet.id,v_app_id,v_event_id,v_idem.id,v_tx_id,
    v_sender_wallet.id,'credit','qr_transfer_credit','MZN',p_amount_minor,
    v_receiver_balance,'qr_payment',v_tx_id::text,'Recebimento por QR Code',
    jsonb_build_object('sender_user_id',v_sender_canonical,'qr_id',v_qr.id)
  );

  select display_name,full_name into v_profile
  from core.profiles where user_id = v_receiver_id limit 1;

  v_response := jsonb_build_object(
    'ok',true,'status','settled','reference',v_reference,
    'transaction_id',v_tx_id,'amount_minor',p_amount_minor,'currency','MZN',
    'recipient_name',coalesce(v_profile.display_name,v_profile.full_name,'Utilizador DeliGo Pay'),
    'sender_balance_minor',v_sender_balance,
    'recipient_balance_minor',v_receiver_balance
  );

  update payments.idempotency_keys
  set status='completed',response_snapshot=v_response,finalized_at=now(),updated_at=now()
  where id=v_idem.id;

  return v_response;
end;
$function$

;
CREATE OR REPLACE FUNCTION public.deligo_pay_resolve_qr(p_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'payments', 'core', 'extensions', 'pg_temp'
AS $function$
declare
  v_qr payments.qr_payment_codes%rowtype;
  v_profile record;
  v_wallet payments.wallet_accounts%rowtype;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if p_token is null or length(p_token) < 32 or length(p_token) > 128 then
    raise exception 'invalid_qr_token';
  end if;

  select * into v_qr
  from payments.qr_payment_codes
  where token_hash = encode(extensions.digest(p_token,'sha256'),'hex')
    and status = 'active'
    and (expires_at is null or expires_at > now())
  limit 1;

  if v_qr.id is null then raise exception 'qr_not_found_or_expired'; end if;

  select * into v_wallet from payments.wallet_accounts
  where id = v_qr.wallet_account_id and status = 'active';
  if v_wallet.id is null then raise exception 'recipient_wallet_unavailable'; end if;

  select display_name,full_name into v_profile
  from core.profiles where user_id = v_qr.owner_user_id limit 1;

  return jsonb_build_object(
    'ok',true,
    'qr_id',v_qr.id,
    'qr_type',v_qr.qr_type,
    'recipient_name',coalesce(v_profile.display_name,v_profile.full_name,'Utilizador DeliGo Pay'),
    'merchant_label',v_qr.label,
    'currency',v_wallet.currency_code
  );
end;
$function$

;
CREATE OR REPLACE FUNCTION public.deligo_pay_revoke_qr(p_qr_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'payments', 'core', 'pg_temp'
AS $function$
declare
  v_user_id uuid := auth.uid();
  v_canonical_user uuid;
  v_count integer;
begin
  if v_user_id is null then raise exception 'not_authenticated'; end if;
  v_canonical_user := core.resolve_canonical_user_id(v_user_id);

  update payments.qr_payment_codes
  set status='revoked',revoked_at=now()
  where id=p_qr_id and owner_user_id=v_canonical_user and status='active';

  get diagnostics v_count = row_count;
  return jsonb_build_object('ok',v_count=1,'revoked',v_count=1);
end;
$function$

;
revoke all on function payments.ensure_global_user_wallet_internal(uuid,text) from public,anon,authenticated;
revoke all on function payments.ensure_deligo_pay_membership(uuid) from public,anon,authenticated;
revoke all on function public.deligo_pay_get_wallet_summary() from public,anon;
revoke all on function public.deligo_pay_create_qr(text,text,timestamptz) from public,anon;
revoke all on function public.deligo_pay_resolve_qr(text) from public,anon;
revoke all on function public.deligo_pay_pay_qr(text,bigint,text) from public,anon;
revoke all on function public.deligo_pay_revoke_qr(uuid) from public,anon;
grant execute on function public.deligo_pay_get_wallet_summary() to authenticated;
grant execute on function public.deligo_pay_create_qr(text,text,timestamptz) to authenticated;
grant execute on function public.deligo_pay_resolve_qr(text) to authenticated;
grant execute on function public.deligo_pay_pay_qr(text,bigint,text) to authenticated;
grant execute on function public.deligo_pay_revoke_qr(uuid) to authenticated;
