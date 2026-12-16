-- Atomic, backward-compatible cancellation/rejection.
-- Unlike an AFTER trigger, this RPC is only used by the new backend. The old
-- backend can continue using its existing update + stock restoration path
-- during a rolling deployment without restoring stock twice.
create or replace function public.cancel_shopping_order_atomic(
  p_order_id uuid,
  p_customer_id uuid,
  p_business_id uuid,
  p_expected_status text,
  p_target_status text,
  p_reason text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  v_order_id uuid;
  v_status public.order_status;
begin
  if p_order_id is null or p_target_status is null or p_expected_status is null
     or p_target_status not in ('cancelled', 'rejected')
     or p_expected_status not in ('pending', 'accepted', 'preparing') then
    raise exception using message = 'ORDER_CANCEL_INVALID: invalid cancellation transition', errcode = 'P0001';
  end if;

  if p_business_id is null then
    if p_customer_id is null or p_target_status <> 'cancelled' or p_expected_status <> 'pending' then
      raise exception using message = 'ORDER_CANCEL_INVALID: customer may only cancel a pending order', errcode = 'P0001';
    end if;

    update public.orders
    set status = 'cancelled',
        cancel_reason = coalesce(nullif(trim(p_reason), ''), 'Cancelled by customer'),
        updated_at = now()
    where id = p_order_id
      and customer_id = p_customer_id
      and status = p_expected_status::public.order_status
    returning id, status into v_order_id, v_status;
  else
    if p_target_status = 'rejected' and p_expected_status <> 'pending' then
      raise exception using message = 'ORDER_CANCEL_INVALID: only pending orders can be rejected', errcode = 'P0001';
    end if;
    if p_target_status = 'cancelled' and p_expected_status not in ('accepted', 'preparing') then
      raise exception using message = 'ORDER_CANCEL_INVALID: order cannot be cancelled at this stage', errcode = 'P0001';
    end if;
    if coalesce(length(trim(p_reason)), 0) = 0 or length(trim(p_reason)) > 300 then
      raise exception using message = 'ORDER_CANCEL_INVALID: a reason is required', errcode = 'P0001';
    end if;

    if not exists (select 1 from public.businesses where id = p_business_id and marketplace::text = 'shopping') then
      raise exception using message = 'ORDER_CANCEL_INVALID: Shopping business not found', errcode = 'P0001';
    end if;

    update public.orders
    set status = p_target_status::public.order_status,
        cancel_reason = p_reason,
        updated_at = now()
    where id = p_order_id
      and business_id = p_business_id
      and status = p_expected_status::public.order_status
    returning id, status into v_order_id, v_status;
  end if;

  if v_order_id is null then
    raise exception using message = 'ORDER_STATUS_CONFLICT: order changed or is not available', errcode = 'P0001';
  end if;

  -- The status update above fires the existing cancellation/refund trigger.
  -- Stock is restored here in the same transaction, exactly once.
  update public.products p
  set stock = p.stock + x.quantity
  from (
    select product_id, sum(quantity)::integer as quantity
    from public.order_items
    where order_id = v_order_id and product_id is not null
    group by product_id
  ) x
  where p.id = x.product_id;

  return jsonb_build_object('id', v_order_id, 'status', v_status);
end;
$function$;

revoke all on function public.cancel_shopping_order_atomic(uuid, uuid, uuid, text, text, text)
  from public, anon, authenticated;
grant execute on function public.cancel_shopping_order_atomic(uuid, uuid, uuid, text, text, text)
  to service_role;
