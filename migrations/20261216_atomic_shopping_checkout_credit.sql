-- Apply wallet credit across all orders from one Shopping checkout atomically.
-- Locks every order in deterministic order, then the customer's wallet, so a
-- multi-business checkout cannot debit one order and strand another mid-request.
create or replace function public.apply_shopping_checkout_credit(
  p_customer_id uuid,
  p_order_ids uuid[],
  p_use boolean default true
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  v_order_id uuid;
  v_order public.orders%rowtype;
  v_order_count integer;
  v_wallet_id uuid;
  v_available bigint;
  v_desired bigint;
  v_delta bigint;
  v_credit_result jsonb := '[]'::jsonb;
  v_paid boolean;
  v_settlement jsonb;
begin
  if p_customer_id is null
     or p_use is null
     or p_order_ids is null
     or cardinality(p_order_ids) < 1
     or cardinality(p_order_ids) > 50
     or array_position(p_order_ids, null) is not null then
    raise exception using message = 'CHECKOUT_CREDIT_INVALID: customer and 1-50 order IDs are required', errcode = 'P0001';
  end if;

  select count(distinct x) into v_order_count
  from unnest(p_order_ids) as x;
  if v_order_count <> cardinality(p_order_ids) then
    raise exception using message = 'CHECKOUT_CREDIT_INVALID: duplicate order IDs', errcode = 'P0001';
  end if;

  -- Lock and validate the complete set before changing any balance.
  perform o.id
  from public.orders o
  join public.businesses b on b.id = o.business_id
  where o.id = any(p_order_ids)
    and o.customer_id = p_customer_id
    and b.marketplace::text = 'shopping'
  order by o.id
  for update of o;

  get diagnostics v_order_count = row_count;
  if v_order_count <> cardinality(p_order_ids) then
    raise exception using message = 'CHECKOUT_CREDIT_INVALID: an order is missing or does not belong to this customer', errcode = 'P0001';
  end if;

  if exists (
    select 1
    from public.orders o
    where o.id = any(p_order_ids)
      and o.customer_id = p_customer_id
      and ((o.payment_status = 'paid' and not p_use)
        or (o.payment_status <> 'paid' and (o.payment_status <> 'unpaid' or o.status in ('cancelled', 'rejected', 'completed'))))
  ) then
    raise exception using message = 'CHECKOUT_CREDIT_INVALID: an order can no longer take wallet credit', errcode = 'P0001';
  end if;

  -- Settlement and cancellation both lock seller wallets before customer wallets.
  -- Pre-create and lock every affected seller wallet in business-ID order to keep
  -- this checkout's lock order consistent with the refund trigger.
  if p_use then
    insert into public.wallet_accounts(owner_id, business_id)
    select distinct b.owner_id, b.id
    from public.businesses b
    join public.orders o on o.business_id = b.id
    where o.id = any(p_order_ids)
    order by b.id
    on conflict (owner_id, business_id) do nothing;

    perform wa.id
    from public.wallet_accounts wa
    join public.businesses b
      on b.id = wa.business_id
     and b.owner_id = wa.owner_id
    where wa.business_id in (
      select distinct o.business_id
      from public.orders o
      where o.id = any(p_order_ids)
    )
    order by wa.business_id, wa.id
    for update of wa;
  end if;

  -- All order and seller-wallet locks are acquired before the customer wallet lock.
  v_wallet_id := public.customer_wallet_id(p_customer_id);
  select available_kobo into v_available
  from public.wallet_accounts
  where id = v_wallet_id
  for update;

  if not found or v_available < 0 then
    raise exception using message = 'CHECKOUT_CREDIT_WALLET: customer wallet is unavailable', errcode = 'P0001';
  end if;

  for v_order_id in
    select x from unnest(p_order_ids) as x order by x
  loop
    select * into v_order from public.orders where id = v_order_id;

    if v_order.payment_status = 'paid' then
      v_credit_result := v_credit_result || jsonb_build_array(jsonb_build_object(
        'order_id', v_order.id,
        'credit_kobo', v_order.credit_applied_kobo,
        'cash_due_kobo', 0,
        'paid', true
      ));
      continue;
    end if;

    if v_order.credit_applied_kobo < 0 or v_order.credit_applied_kobo > v_order.total_kobo then
      raise exception using message = 'CHECKOUT_CREDIT_INVALID: existing order credit is inconsistent', errcode = 'P0001';
    end if;

    v_desired := case when p_use
      then least(v_available + v_order.credit_applied_kobo, v_order.total_kobo)
      else 0
    end;
    v_delta := v_desired - v_order.credit_applied_kobo;

    if v_delta > 0 then
      update public.wallet_accounts
      set available_kobo = available_kobo - v_delta
      where id = v_wallet_id and available_kobo >= v_delta;
      if not found then
        raise exception using message = 'CHECKOUT_CREDIT_WALLET: insufficient wallet balance', errcode = 'P0001';
      end if;
      v_available := v_available - v_delta;
      insert into public.wallet_transactions(wallet_id, kind, amount_kobo, note)
      values (v_wallet_id, 'credit_spent', -v_delta, 'Applied to a Shopping checkout order');
    elsif v_delta < 0 then
      update public.wallet_accounts
      set available_kobo = available_kobo - v_delta
      where id = v_wallet_id;
      v_available := v_available - v_delta;
      insert into public.wallet_transactions(wallet_id, kind, amount_kobo, note)
      values (v_wallet_id, 'credit_restored', -v_delta, 'Released from a Shopping checkout order');
    end if;

    update public.orders
    set credit_applied_kobo = v_desired
    where id = v_order.id;

    v_paid := false;
    if v_desired = v_order.total_kobo then
      -- Existing settlement RPC and its accounting writes stay in this transaction.
      v_settlement := public.settle_credit_order(v_order.id, p_customer_id);
      v_paid := true;
    end if;

    v_credit_result := v_credit_result || jsonb_build_array(jsonb_build_object(
      'order_id', v_order.id,
      'credit_kobo', v_desired,
      'cash_due_kobo', v_order.total_kobo - v_desired,
      'paid', v_paid
    ));
  end loop;

  return v_credit_result;
end;
$function$;

revoke all on function public.apply_shopping_checkout_credit(uuid, uuid[], boolean)
  from public, anon, authenticated;
grant execute on function public.apply_shopping_checkout_credit(uuid, uuid[], boolean)
  to service_role;
