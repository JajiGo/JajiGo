-- Retry the same Paystack webhook when its verified transfer state was non-terminal.
-- Terminal event outcomes remain idempotent; no wallet movement is repeated.
begin;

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
  prior_outcome text;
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
    -- Paystack may retry the same signed webhook after its verification API
    -- changes from pending/mismatch to a conclusive state. Reprocess only
    -- previously non-terminal outcomes; terminal events remain idempotent.
    select outcome into prior_outcome
    from public.paystack_withdrawal_events
    where event_key=p_event_key
    for update;

    if prior_outcome in (
      'non_final','stale_non_final','unknown_state_frozen',
      'verification_mismatch','orphan','unknown_status'
    ) then
      update public.paystack_withdrawal_events
      set event_type=coalesce(nullif(p_event_type,''),'unknown'),
          transfer_reference=p_transfer_reference,
          transfer_status=coalesce(nullif(final_status,''),'unknown'),
          amount_kobo=p_amount_kobo,
          currency=p_currency,
          outcome='received',
          processed_at=null
      where event_key=p_event_key;
    else
      return jsonb_build_object('status','duplicate_event');
    end if;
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

commit;
