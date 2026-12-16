-- Harden admin withdrawal decisions.
-- The request row lock makes paid/rejected transitions single-winner under retries.
-- Rejection restores the reserved balance and writes its ledger entry atomically.

begin;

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
  wr withdrawal_requests;
  owner uuid;
begin
  if p_action not in ('paid', 'reject') then
    raise exception 'bad action';
  end if;

  if p_action = 'reject' and nullif(btrim(p_note), '') is null then
    raise exception 'rejection_reason_required';
  end if;

  if p_admin is null then
    raise exception 'admin_required';
  end if;

  select * into wr
  from withdrawal_requests
  where id = p_id
  for update;

  if not found then
    raise exception 'not found';
  end if;

  if wr.status <> 'pending' then
    raise exception 'already_decided';
  end if;

  -- Lock the wallet before restoring a rejected reservation. The request
  -- row remains locked until this transaction commits, so a retry cannot
  -- execute this credit a second time.
  select owner_id into owner
  from wallet_accounts
  where id = wr.wallet_id
  for update;

  if not found then
    raise exception 'wallet_not_found';
  end if;

  if p_action = 'paid' then
    update withdrawal_requests
      set status = 'paid', paid_at = now(), admin_note = nullif(btrim(p_note), '')
      where id = p_id;
    insert into notifications (user_id, title, body, kind)
      values (owner, 'Withdrawal paid',
        'Your withdrawal has been sent to your bank account.', 'withdrawal');
  else
    update withdrawal_requests
      set status = 'rejected', admin_note = btrim(p_note)
      where id = p_id;

    update wallet_accounts
      set available_kobo = available_kobo + wr.amount_kobo
      where id = wr.wallet_id;

    insert into wallet_transactions (wallet_id, kind, amount_kobo, note)
      values (wr.wallet_id, 'adjustment', wr.amount_kobo,
        'Withdrawal rejected, money returned');

    insert into notifications (user_id, title, body, kind)
      values (owner, 'Withdrawal rejected',
        btrim(p_note), 'withdrawal');
  end if;

  insert into financial_audit_log
    (actor_id, action, entity, entity_id, details)
  values (
    p_admin, 'withdrawal_' || p_action, 'withdrawal_requests', p_id::text,
    jsonb_build_object('note', nullif(btrim(p_note), ''),
      'amount_kobo', wr.amount_kobo, 'wallet_id', wr.wallet_id)
  );

  return jsonb_build_object('status', p_action);
end
$function$;

revoke all on function public.decide_withdrawal(uuid, uuid, text, text)
  from public, anon, authenticated;
grant execute on function public.decide_withdrawal(uuid, uuid, text, text)
  to service_role;

commit;
