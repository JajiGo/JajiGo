-- Paystack withdrawal transfer state machine.
-- Additive only: preserves existing withdrawal status values and wallet ledger.
-- This migration does not initiate transfers or change any existing withdrawal.

begin;

alter table public.withdrawal_requests
  add column if not exists transfer_reference text,
  add column if not exists transfer_recipient_code text,
  add column if not exists transfer_code text,
  add column if not exists transfer_status text not null default 'not_started',
  add column if not exists transfer_failure_reason text,
  add column if not exists transfer_started_at timestamptz,
  add column if not exists transfer_verified_at timestamptz,
  add column if not exists funds_released_at timestamptz,
  add column if not exists transfer_admin_id uuid;

alter table public.withdrawal_requests
  drop constraint if exists withdrawal_requests_transfer_status_check;
alter table public.withdrawal_requests
  add constraint withdrawal_requests_transfer_status_check
  check (transfer_status in (
    'not_started','pending','otp','received','success','failed',
    'reversed','abandoned','blocked','rejected','unknown'
  ));

-- Legacy rows previously marked paid by an admin click have no stored
-- provider reference. Preserve their historical status and wallet balance,
-- but flag the transfer evidence as unknown so no later flow treats them as
-- verified or attempts an automatic retry/refund.
update public.withdrawal_requests
set transfer_status='unknown',
    transfer_failure_reason='Legacy paid withdrawal has no stored Paystack transfer reference; manual reconciliation required.'
where status='paid'
  and transfer_reference is null
  and transfer_status='not_started';

create unique index if not exists withdrawal_transfer_reference_unique
  on public.withdrawal_requests(transfer_reference)
  where transfer_reference is not null;

create table if not exists public.paystack_withdrawal_events (
  event_key text primary key,
  event_type text not null,
  transfer_reference text,
  transfer_status text not null,
  amount_kobo bigint,
  currency text,
  outcome text not null default 'received',
  created_at timestamptz not null default now(),
  processed_at timestamptz
);

create index if not exists paystack_withdrawal_events_reference_idx
  on public.paystack_withdrawal_events(transfer_reference, created_at desc);

revoke all on table public.paystack_withdrawal_events from public,anon,authenticated,service_role;

-- A reference and recipient are persisted BEFORE calling Paystack. Retrying
-- the same preparation is safe; changing either value after preparation is not.
create or replace function public.prepare_withdrawal_transfer(
  p_id uuid,
  p_admin uuid,
  p_reference text,
  p_recipient_code text,
  p_transfer_code text default null
) returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  wr public.withdrawal_requests;
  actor_role text;
  actor_active boolean;
begin
  if p_admin is null then raise exception 'admin_required'; end if;

  select role, is_active into actor_role, actor_active
  from public.profiles
  where id = p_admin
  for share;

  if actor_role is distinct from 'admin' or actor_active is distinct from true then
    raise exception 'admin_required';
  end if;
  if p_reference is null or p_reference !~ '^[a-z0-9_-]{16,50}$' then raise exception 'invalid_transfer_reference'; end if;
  if nullif(btrim(p_recipient_code), '') is null then raise exception 'recipient_required'; end if;

  select * into wr
  from public.withdrawal_requests
  where id = p_id
  for update;
  if not found then raise exception 'withdrawal_not_found'; end if;
  if wr.status not in ('pending','approved') then raise exception 'withdrawal_not_payable'; end if;
  if nullif(wr.bank_code, '') is null or wr.account_number !~ '^[0-9]{10}$' then
    raise exception 'bank_details_incomplete';
  end if;

  if wr.transfer_reference is not null then
    if wr.transfer_reference <> p_reference
       or wr.transfer_recipient_code <> p_recipient_code then
      raise exception 'transfer_already_prepared';
    end if;
    if wr.transfer_status in ('success','failed','reversed','abandoned','blocked','rejected') then
      raise exception 'transfer_already_final';
    end if;
    return jsonb_build_object(
      'status','already_prepared',
      'withdrawal_id',wr.id,
      'reference',wr.transfer_reference,
      'recipient_code',wr.transfer_recipient_code,
      'transfer_status',wr.transfer_status
    );
  end if;

  update public.withdrawal_requests
  set transfer_reference = p_reference,
      transfer_recipient_code = p_recipient_code,
      transfer_code = nullif(p_transfer_code,''),
      transfer_status = 'pending',
      transfer_started_at = now(),
      transfer_admin_id = p_admin
  where id = p_id;

  insert into public.financial_audit_log(actor_id,action,entity,entity_id,details)
  values (
    p_admin,'withdrawal_transfer_prepared','withdrawal_requests',p_id::text,
    jsonb_build_object('amount_kobo',wr.amount_kobo,'reference',p_reference)
  );

  return jsonb_build_object(
    'status','prepared',
    'withdrawal_id',p_id,
    'reference',p_reference,
    'recipient_code',p_recipient_code,
    'transfer_status','pending'
  );
end
$function$;

-- Persist non-final provider responses (pending/OTP/received) without
-- changing wallet balances. Final statuses must use the verified-event RPC.
create or replace function public.set_withdrawal_transfer_state(
  p_id uuid,
  p_admin uuid,
  p_reference text,
  p_status text,
  p_transfer_code text default null
) returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  wr public.withdrawal_requests;
  actor_role text;
  actor_active boolean;
begin
  if p_admin is null then raise exception 'admin_required'; end if;

  select role, is_active into actor_role, actor_active
  from public.profiles
  where id = p_admin
  for share;

  if actor_role is distinct from 'admin' or actor_active is distinct from true then
    raise exception 'admin_required';
  end if;
  if p_reference is null or nullif(btrim(p_reference),'') is null then
    raise exception 'transfer_reference_required';
  end if;
  if p_status is null or p_status not in ('pending','otp','received','unknown') then
    raise exception 'non_final_transfer_status_required';
  end if;

  select * into wr
  from public.withdrawal_requests
  where id=p_id
  for update;
  if not found then raise exception 'withdrawal_not_found'; end if;
  if wr.status not in ('pending','approved') or wr.funds_released_at is not null then
    raise exception 'withdrawal_not_payable';
  end if;
  if wr.transfer_reference is distinct from p_reference then
    raise exception 'transfer_reference_mismatch';
  end if;
  if wr.transfer_status in ('success','failed','reversed','abandoned','blocked','rejected') then
    raise exception 'transfer_already_final';
  end if;
  if wr.transfer_status='unknown' and p_status<>'unknown' then
    raise exception 'transfer_requires_reconciliation';
  end if;
  -- Provider responses can arrive out of order. Never let an older non-final
  -- state erase evidence that the transfer advanced to OTP or was received.
  if (wr.transfer_status='otp' and p_status='pending')
     or (wr.transfer_status='received' and p_status in ('pending','otp')) then
    raise exception 'transfer_state_regression';
  end if;

  update public.withdrawal_requests
  set transfer_status=p_status,
      transfer_code=coalesce(nullif(p_transfer_code,''),transfer_code)
  where id=p_id;

  insert into public.financial_audit_log(actor_id,action,entity,entity_id,details)
  values(
    p_admin,'withdrawal_transfer_state_updated','withdrawal_requests',p_id::text,
    jsonb_build_object('reference',p_reference,'transfer_status',p_status)
  );

  return jsonb_build_object('status',p_status,'withdrawal_id',p_id);
end
$function$;

-- Release a reservation only when Paystack explicitly rejected initiation
-- and a subsequent verification lookup confirms that no transfer was created.
create or replace function public.release_uncreated_withdrawal_transfer(
  p_id uuid,
  p_admin uuid,
  p_reference text,
  p_reason text
) returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  wr public.withdrawal_requests;
  actor_role text;
  actor_active boolean;
  owner uuid;
begin
  if p_admin is null then raise exception 'admin_required'; end if;

  select role, is_active into actor_role, actor_active
  from public.profiles
  where id = p_admin
  for share;

  if actor_role is distinct from 'admin' or actor_active is distinct from true then
    raise exception 'admin_required';
  end if;
  if p_reference is null or nullif(btrim(p_reference),'') is null then
    raise exception 'transfer_reference_required';
  end if;
  if nullif(btrim(p_reason),'') is null then raise exception 'failure_reason_required'; end if;

  select * into wr from public.withdrawal_requests where id=p_id for update;
  if not found then raise exception 'withdrawal_not_found'; end if;
  if wr.status not in ('pending','approved') or wr.transfer_reference is distinct from p_reference then
    raise exception 'withdrawal_not_payable';
  end if;
  if wr.transfer_status <> 'pending' or wr.transfer_code is not null
     or wr.transfer_verified_at is not null or wr.funds_released_at is not null then
    raise exception 'transfer_not_proven_uncreated';
  end if;

  select owner_id into owner from public.wallet_accounts where id=wr.wallet_id for update;
  if not found then raise exception 'wallet_not_found'; end if;

  update public.withdrawal_requests
  set status='rejected',
      transfer_status='failed',
      transfer_failure_reason=left(btrim(p_reason),300),
      funds_released_at=now(),
      admin_note='Paystack rejected transfer initiation; no transfer was found.'
  where id=p_id;

  update public.wallet_accounts
  set available_kobo=available_kobo+wr.amount_kobo
  where id=wr.wallet_id;

  insert into public.wallet_transactions(wallet_id,kind,amount_kobo,note)
  values(wr.wallet_id,'adjustment',wr.amount_kobo,'Paystack rejected transfer before creation; reserved funds returned');

  insert into public.notifications(user_id,title,body,kind)
  values(owner,'Withdrawal not completed',
    'Paystack could not create the bank transfer. The reserved amount has been returned to your JajiGo Wallet.','withdrawal');

  insert into public.financial_audit_log(actor_id,action,entity,entity_id,details)
  values(p_admin,'withdrawal_transfer_not_created','withdrawal_requests',p_id::text,
    jsonb_build_object('reference',p_reference,'amount_kobo',wr.amount_kobo,'reason',left(btrim(p_reason),300)));

  return jsonb_build_object('status','funds_released','withdrawal_id',p_id);
end
$function$;

-- This function is called only after the server verifies the signed webhook
-- AND fetches the transfer from Paystack's verification endpoint. It never
-- trusts a webhook payload alone to mark a payout successful.
create or replace function public.record_paystack_withdrawal_event(
  p_event_key text,
  p_event_type text,
  p_transfer_reference text,
  p_transfer_status text,
  p_amount_kobo bigint,
  p_currency text,
  p_recipient_code text,
  p_account_number text,
  p_bank_code text,
  p_transfer_code text default null,
  p_failure_reason text default null
) returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  wr public.withdrawal_requests;
  inserted_count integer;
  existing_outcome text;
  final_status text := lower(coalesce(p_transfer_status,''));
  released boolean := false;
begin
  if p_event_key is null or p_event_key !~ '^[a-f0-9]{64}$' then raise exception 'invalid_event_key'; end if;
  if nullif(btrim(p_transfer_reference),'') is null then raise exception 'transfer_reference_required'; end if;

  insert into public.paystack_withdrawal_events(
    event_key,event_type,transfer_reference,transfer_status,amount_kobo,currency
  ) values (
    p_event_key,coalesce(nullif(p_event_type,''),'unknown'),p_transfer_reference,
    coalesce(nullif(final_status,''),'unknown'),p_amount_kobo,p_currency
  ) on conflict(event_key) do nothing;
  get diagnostics inserted_count = row_count;
  if inserted_count = 0 then
    -- A retried webhook may be re-verified against a newer provider state.
    -- Reprocess only events previously observed as non-final; terminal,
    -- mismatched, orphaned, and unknown-state events remain deduplicated/frozen.
    select outcome into existing_outcome
    from public.paystack_withdrawal_events
    where event_key=p_event_key
    for update;

    if coalesce(existing_outcome,'') not in ('non_final','stale_non_final') then
      return jsonb_build_object('status','duplicate_event');
    end if;

    update public.paystack_withdrawal_events
    set event_type=coalesce(nullif(p_event_type,''),'unknown'),
        transfer_reference=p_transfer_reference,
        transfer_status=coalesce(nullif(final_status,''),'unknown'),
        amount_kobo=p_amount_kobo,
        currency=p_currency,
        outcome='received',
        processed_at=null
    where event_key=p_event_key;
  end if;

  select * into wr
  from public.withdrawal_requests
  where transfer_reference = p_transfer_reference
  for update;

  if not found then
    update public.paystack_withdrawal_events
    set outcome='orphan',processed_at=now()
    where event_key=p_event_key;
    return jsonb_build_object('status','orphan_event');
  end if;

  if p_amount_kobo is null or p_amount_kobo <= 0 or wr.amount_kobo <> p_amount_kobo
     or upper(coalesce(p_currency,'')) <> 'NGN'
     or wr.transfer_recipient_code is distinct from p_recipient_code
     or wr.account_number is distinct from p_account_number
     or wr.bank_code is distinct from p_bank_code then
    update public.paystack_withdrawal_events
    set outcome='verification_mismatch',processed_at=now()
    where event_key=p_event_key;
    return jsonb_build_object('status','verification_mismatch');
  end if;

  if final_status not in (
    'pending','otp','received','success','failed','reversed',
    'abandoned','blocked','rejected'
  ) then
    update public.withdrawal_requests
    set transfer_status='unknown',
        transfer_failure_reason='Unrecognized Paystack transfer status'
    where id=wr.id and transfer_status not in ('success','failed','reversed','abandoned','blocked','rejected');
    update public.paystack_withdrawal_events
    set outcome='unknown_status',processed_at=now()
    where event_key=p_event_key;
    return jsonb_build_object('status','unknown_status');
  end if;

  if final_status in ('pending','otp','received') then
    -- Webhook deliveries may be delayed or reordered. Keep an unknown state
    -- frozen until an administrator performs an explicit Paystack recheck.
    if wr.transfer_status='unknown' and coalesce(p_event_type,'') not like 'admin.transfer.%' then
      update public.paystack_withdrawal_events
      set outcome='unknown_state_frozen',processed_at=now()
      where event_key=p_event_key;
      return jsonb_build_object('status','unknown_state_frozen');
    end if;
    -- Ignore stale non-final states rather than regressing a transfer.
    if (wr.transfer_status='otp' and final_status='pending')
       or (wr.transfer_status='received' and final_status in ('pending','otp')) then
      update public.paystack_withdrawal_events
      set outcome='stale_non_final',processed_at=now()
      where event_key=p_event_key;
      return jsonb_build_object('status','stale_non_final');
    end if;
    if wr.transfer_status not in ('success','failed','reversed','abandoned','blocked','rejected') then
      update public.withdrawal_requests
      set transfer_status=final_status,
          transfer_code=coalesce(nullif(p_transfer_code,''),transfer_code)
      where id=wr.id;
    end if;
    update public.paystack_withdrawal_events
    set outcome='non_final',processed_at=now()
    where event_key=p_event_key;
    return jsonb_build_object('status','non_final');
  end if;

  if final_status='success' then
    if wr.funds_released_at is not null or wr.status='rejected' then
      update public.paystack_withdrawal_events
      set outcome='success_after_funds_release',processed_at=now()
      where event_key=p_event_key;
      return jsonb_build_object('status','conflict_funds_already_released');
    end if;

    if wr.status <> 'paid' then
      update public.withdrawal_requests
      set status='paid',
          paid_at=coalesce(paid_at,now()),
          transfer_status='success',
          transfer_verified_at=now(),
          transfer_code=coalesce(nullif(p_transfer_code,''),transfer_code),
          transfer_failure_reason=null
      where id=wr.id;

      insert into public.notifications(user_id,title,body,kind)
      select wa.owner_id,'Withdrawal paid',
        'Your withdrawal has been verified as successfully sent to your bank account.','withdrawal'
      from public.wallet_accounts wa where wa.id=wr.wallet_id;

      insert into public.financial_audit_log(actor_id,action,entity,entity_id,details)
      values (
        wr.transfer_admin_id,'withdrawal_transfer_verified','withdrawal_requests',wr.id::text,
        jsonb_build_object('amount_kobo',wr.amount_kobo,'reference',p_transfer_reference)
      );
    else
      update public.withdrawal_requests
      set transfer_status='success',transfer_verified_at=coalesce(transfer_verified_at,now())
      where id=wr.id;
    end if;

    update public.paystack_withdrawal_events
    set outcome='success_verified',processed_at=now()
    where event_key=p_event_key;
    return jsonb_build_object('status','success_verified','withdrawal_id',wr.id);
  end if;

  -- A failure before payout or a verified reversal after payout returns the
  -- reserved funds exactly once. A late "failed" event cannot undo a success;
  -- only a verified "reversed" state can reverse an already-paid transfer.
  if wr.status='paid' and final_status <> 'reversed' then
    update public.paystack_withdrawal_events
    set outcome='late_failure_ignored',processed_at=now()
    where event_key=p_event_key;
    return jsonb_build_object('status','late_failure_ignored');
  end if;

  if wr.funds_released_at is null then
    update public.wallet_accounts
    set available_kobo=available_kobo+wr.amount_kobo
    where id=wr.wallet_id;
    if not found then raise exception 'wallet_not_found'; end if;

    insert into public.wallet_transactions(wallet_id,kind,amount_kobo,note)
    values (
      wr.wallet_id,'adjustment',wr.amount_kobo,
      case when final_status='reversed'
        then 'Paystack withdrawal reversed; reserved funds returned'
        else 'Paystack withdrawal failed; reserved funds returned'
      end
    );

    update public.withdrawal_requests
    set status='rejected',
        transfer_status=final_status,
        transfer_failure_reason=left(coalesce(nullif(p_failure_reason,''),'Paystack transfer '||final_status),300),
        funds_released_at=now()
    where id=wr.id;
    released := true;

    insert into public.notifications(user_id,title,body,kind)
    select wa.owner_id,'Withdrawal not completed',
      'Your bank transfer could not be completed. The reserved amount has been returned to your JajiGo Wallet.','withdrawal'
    from public.wallet_accounts wa where wa.id=wr.wallet_id;

    insert into public.financial_audit_log(actor_id,action,entity,entity_id,details)
    values (
      wr.transfer_admin_id,'withdrawal_transfer_'||final_status,'withdrawal_requests',wr.id::text,
      jsonb_build_object('amount_kobo',wr.amount_kobo,'reference',p_transfer_reference,
                         'funds_released',true)
    );
  else
    update public.withdrawal_requests
    set transfer_status=final_status,
        transfer_failure_reason=left(coalesce(nullif(p_failure_reason,''),transfer_failure_reason),300)
    where id=wr.id;
  end if;

  update public.paystack_withdrawal_events
  set outcome=case when released then 'funds_released' else 'already_released' end,
      processed_at=now()
  where event_key=p_event_key;

  return jsonb_build_object(
    'status',case when released then 'funds_released' else 'already_released' end,
    'withdrawal_id',wr.id
  );
end
$function$;

-- Manual rejection is blocked while a transfer is in flight, and records
-- funds_released_at so a later webhook cannot refund the same reservation twice.
create or replace function public.decide_withdrawal(
  p_id uuid,
  p_admin uuid,
  p_action text,
  p_note text
) returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  wr public.withdrawal_requests;
  actor_role text;
  actor_active boolean;
  owner uuid;
begin
  if p_action not in ('paid','reject') then raise exception 'bad action'; end if;
  if p_action='reject' and nullif(btrim(p_note),'') is null then
    raise exception 'rejection_reason_required';
  end if;
  if p_admin is null then raise exception 'admin_required'; end if;

  select role, is_active into actor_role, actor_active
  from public.profiles
  where id = p_admin
  for share;

  if actor_role is distinct from 'admin' or actor_active is distinct from true then
    raise exception 'admin_required';
  end if;

  select * into wr from public.withdrawal_requests where id=p_id for update;
  if not found then raise exception 'not found'; end if;
  if p_action='paid' then raise exception 'payout_transfer_required'; end if;
  if wr.status not in ('pending','approved') then raise exception 'already_decided'; end if;
  if wr.transfer_status in ('pending','otp','received','unknown') then
    raise exception 'transfer_in_progress';
  end if;

  select owner_id into owner from public.wallet_accounts where id=wr.wallet_id for update;
  if not found then raise exception 'wallet_not_found'; end if;

  update public.withdrawal_requests
  set status='rejected',admin_note=btrim(p_note),funds_released_at=coalesce(funds_released_at,now())
  where id=p_id and status in ('pending','approved');
  if not found then raise exception 'already_decided'; end if;

  update public.wallet_accounts
  set available_kobo=available_kobo+wr.amount_kobo
  where id=wr.wallet_id;

  insert into public.wallet_transactions(wallet_id,kind,amount_kobo,note)
  values(wr.wallet_id,'adjustment',wr.amount_kobo,'Withdrawal rejected, money returned');

  insert into public.notifications(user_id,title,body,kind)
  values(owner,'Withdrawal rejected',btrim(p_note),'withdrawal');

  insert into public.financial_audit_log(actor_id,action,entity,entity_id,details)
  values(p_admin,'withdrawal_reject','withdrawal_requests',p_id::text,
    jsonb_build_object('note',btrim(p_note),'amount_kobo',wr.amount_kobo,'wallet_id',wr.wallet_id));

  return jsonb_build_object('status','reject','withdrawal_id',p_id);
end
$function$;

-- Attach verified provider evidence to a historical paid withdrawal whose
-- original admin action predated stored Paystack references. This never moves
-- money or changes the historical paid status.
create or replace function public.record_legacy_paid_withdrawal_verification(
  p_id uuid,
  p_admin uuid,
  p_reference text,
  p_recipient_code text,
  p_transfer_code text,
  p_amount_kobo bigint,
  p_currency text,
  p_account_number text,
  p_bank_code text,
  p_transfer_status text
) returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  wr public.withdrawal_requests;
  actor_role text;
  actor_active boolean;
begin
  if p_admin is null then raise exception 'admin_required'; end if;

  select role, is_active into actor_role, actor_active
  from public.profiles
  where id = p_admin
  for share;

  if actor_role is distinct from 'admin' or actor_active is distinct from true then
    raise exception 'admin_required';
  end if;
  if p_reference is null or p_reference !~ '^[A-Za-z0-9_-]{8,100}$' then
    raise exception 'invalid_transfer_reference';
  end if;
  if nullif(btrim(p_recipient_code),'') is null then raise exception 'recipient_required'; end if;
  if lower(coalesce(p_transfer_status,'')) <> 'success' then
    raise exception 'legacy_transfer_not_successful';
  end if;

  select * into wr
  from public.withdrawal_requests
  where id=p_id
  for update;
  if not found then raise exception 'withdrawal_not_found'; end if;
  if wr.status <> 'paid' or wr.transfer_status <> 'unknown'
     or wr.transfer_reference is not null then
    raise exception 'not_eligible_for_legacy_reconciliation';
  end if;
  if p_amount_kobo is null or p_amount_kobo <> wr.amount_kobo
     or upper(coalesce(p_currency,'')) <> 'NGN'
     or p_account_number is distinct from wr.account_number
     or nullif(btrim(p_bank_code),'') is null
     or (wr.bank_code is not null and p_bank_code is distinct from wr.bank_code) then
    raise exception 'legacy_transfer_verification_mismatch';
  end if;

  update public.withdrawal_requests
  set bank_code=coalesce(bank_code,p_bank_code),
      transfer_reference=p_reference,
      transfer_recipient_code=p_recipient_code,
      transfer_code=nullif(p_transfer_code,''),
      transfer_status='success',
      transfer_verified_at=now(),
      transfer_admin_id=p_admin,
      transfer_failure_reason=null
  where id=p_id;

  insert into public.financial_audit_log(actor_id,action,entity,entity_id,details)
  values(
    p_admin,'legacy_withdrawal_transfer_verified','withdrawal_requests',p_id::text,
    jsonb_build_object(
      'amount_kobo',wr.amount_kobo,
      'reference',p_reference,
      'recipient_code',p_recipient_code,
      'evidence_status','success'
    )
  );

  return jsonb_build_object('status','legacy_transfer_verified','withdrawal_id',p_id);
end
$function$;

revoke all on function public.record_legacy_paid_withdrawal_verification(uuid,uuid,text,text,text,bigint,text,text,text,text)
  from public,anon,authenticated;
grant execute on function public.record_legacy_paid_withdrawal_verification(uuid,uuid,text,text,text,bigint,text,text,text,text)
  to service_role;

revoke all on function public.prepare_withdrawal_transfer(uuid,uuid,text,text,text)
  from public,anon,authenticated;
grant execute on function public.prepare_withdrawal_transfer(uuid,uuid,text,text,text)
  to service_role;
revoke all on function public.set_withdrawal_transfer_state(uuid,uuid,text,text,text)
  from public,anon,authenticated,service_role;
grant execute on function public.set_withdrawal_transfer_state(uuid,uuid,text,text,text)
  to service_role;
revoke all on function public.release_uncreated_withdrawal_transfer(uuid,uuid,text,text)
  from public,anon,authenticated,service_role;
grant execute on function public.release_uncreated_withdrawal_transfer(uuid,uuid,text,text)
  to service_role;
revoke all on function public.record_paystack_withdrawal_event(text,text,text,text,bigint,text,text,text,text,text,text)
  from public,anon,authenticated;
grant execute on function public.record_paystack_withdrawal_event(text,text,text,text,bigint,text,text,text,text,text,text)
  to service_role;
revoke all on function public.decide_withdrawal(uuid,uuid,text,text)
  from public,anon,authenticated;
grant execute on function public.decide_withdrawal(uuid,uuid,text,text)
  to service_role;

commit;
