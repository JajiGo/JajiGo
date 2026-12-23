-- M1: count mixed carts as Morning Rush when any line is a breakfast item,
-- and enforce the daily cap under the business-row lock inside checkout.
begin;
-- Atomic, idempotent Shopping checkout.
-- All business orders, order items, stock deductions, promotion attribution and cart
-- removal commit together or roll back together.
create table if not exists public.shopping_checkout_requests (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null references public.profiles(id) on delete cascade,
  request_key uuid not null,
  response jsonb,
  created_at timestamptz not null default now(),
  unique (customer_id, request_key)
);

alter table public.shopping_checkout_requests enable row level security;
revoke all on public.shopping_checkout_requests from public, anon, authenticated;
grant all on public.shopping_checkout_requests to service_role;

create index if not exists shopping_checkout_requests_created_at_idx
  on public.shopping_checkout_requests(created_at);

create or replace function public.create_shopping_checkout(
  p_customer_id uuid,
  p_fulfilment text,
  p_delivery_address text default null,
  p_scheduled_for timestamptz default null,
  p_visitor_key uuid default null,
  p_request_key uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  v_key uuid := coalesce(p_request_key, gen_random_uuid());
  v_request_id uuid;
  v_response jsonb;
  v_cart_count integer;
  v_line_count integer := 0;
  v_item record;
  v_shop_id uuid;
  v_subtotal bigint;
  v_delivery_fee bigint;
  v_base_fee bigint;
  v_is_morning boolean;
  v_morning_max_orders integer;
  v_morning_order_count integer;
  v_lagos_day_start timestamptz;
  v_order public.orders%rowtype;
  v_orders jsonb := '[]'::jsonb;
  v_lines jsonb := '[]'::jsonb;
  v_product_id uuid;
  v_code_bytes bytea;
  v_delivery_code text;
begin
  -- Retain idempotency keys for 90 days without allowing the table to grow forever.
  delete from public.shopping_checkout_requests where created_at < now() - interval '90 days';

  if p_customer_id is null then
    raise exception using message = 'CHECKOUT_INVALID: customer is required', errcode = 'P0001';
  end if;
  if p_fulfilment not in ('delivery', 'pickup') then
    raise exception using message = 'CHECKOUT_INVALID: invalid fulfilment', errcode = 'P0001';
  end if;
  if p_fulfilment = 'delivery' and coalesce(trim(p_delivery_address), '') = '' then
    raise exception using message = 'CHECKOUT_INVALID: delivery address is required', errcode = 'P0001';
  end if;
  if not exists (select 1 from public.profiles where id = p_customer_id) then
    raise exception using message = 'CHECKOUT_INVALID: customer not found', errcode = 'P0001';
  end if;

  insert into public.shopping_checkout_requests(customer_id, request_key)
  values (p_customer_id, v_key)
  on conflict (customer_id, request_key) do nothing
  returning id into v_request_id;

  if v_request_id is null then
    select response into v_response
    from public.shopping_checkout_requests
    where customer_id = p_customer_id and request_key = v_key
    for update;
    if v_response is null then
      raise exception using message = 'CHECKOUT_IN_PROGRESS: retry shortly', errcode = 'P0001';
    end if;
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', o.id,
      'status', o.status,
      'total_kobo', o.total_kobo,
      'business_id', o.business_id,
      'payment_status', o.payment_status,
      'credit_applied_kobo', o.credit_applied_kobo
    ) order by x.ordinality), '[]'::jsonb)
    into v_orders
    from jsonb_array_elements(v_response->'orders') with ordinality as x(value, ordinality)
    join public.orders o on o.id = (x.value->>'id')::uuid;
    return jsonb_build_object(
      'orders', v_orders,
      'message', coalesce(v_response->>'message', 'Order placed. Payment comes in a later step.'),
      'replayed', true
    );
  end if;

  select count(*) into v_cart_count
  from public.shopping_cart_items
  where customer_id = p_customer_id;
  if v_cart_count = 0 then
    raise exception using message = 'CHECKOUT_EMPTY: your cart is empty', errcode = 'P0001';
  end if;

  select (value #>> '{}')::bigint into v_base_fee
  from public.platform_settings where key = 'base_delivery_fee_kobo';
  if not found or v_base_fee is null or v_base_fee < 0 then
    raise exception using message = 'CHECKOUT_CONFIG: delivery fee setting is invalid', errcode = 'P0001';
  end if;

  -- Lock cart and product rows in a deterministic order, then reserve stock.
  for v_item in
    select c.product_id, c.quantity, p.business_id, p.name, p.price_kobo,
           p.discount_percent, p.stock, p.is_available, p.is_approved,
           p.is_morning_rush, b.marketplace::text as marketplace,
           b.verification::text as verification
    from public.shopping_cart_items c
    join public.products p on p.id = c.product_id
    join public.businesses b on b.id = p.business_id
    where c.customer_id = p_customer_id
    order by p.id
    for update of c, p, b
  loop
    v_line_count := v_line_count + 1;
    if v_item.marketplace <> 'shopping' or v_item.verification <> 'approved'
       or not coalesce(v_item.is_available, false)
       or not coalesce(v_item.is_approved, false) then
      raise exception using message = 'CHECKOUT_UNAVAILABLE: a cart product is no longer available', errcode = 'P0001';
    end if;
    if v_item.quantity is null or v_item.quantity < 1 or v_item.quantity > 50 then
      raise exception using message = 'CHECKOUT_INVALID: invalid cart quantity', errcode = 'P0001';
    end if;

    update public.products
    set stock = stock - v_item.quantity
    where id = v_item.product_id and stock >= v_item.quantity;
    if not found then
      raise exception using message = 'CHECKOUT_STOCK: not enough stock for ' || v_item.name, errcode = 'P0001';
    end if;

    v_lines := v_lines || jsonb_build_array(jsonb_build_object(
      'product_id', v_item.product_id,
      'business_id', v_item.business_id,
      'name', v_item.name,
      'unit_price_kobo', round(v_item.price_kobo::numeric *
        (100 - coalesce(v_item.discount_percent, 0)) / 100)::bigint,
      'quantity', v_item.quantity,
      'discount_percent', coalesce(v_item.discount_percent, 0),
      'is_morning_rush', coalesce(v_item.is_morning_rush, false)
    ));
  end loop;

  if v_line_count <> v_cart_count then
    raise exception using message = 'CHECKOUT_UNAVAILABLE: a cart product could not be loaded', errcode = 'P0001';
  end if;

  -- Create one order per Shopping business, but within this single transaction.
  for v_shop_id in
    select distinct (x.value->>'business_id')::uuid
    from jsonb_array_elements(v_lines) x
    order by 1
  loop
    select
      coalesce(sum((x.value->>'unit_price_kobo')::bigint *
                   (x.value->>'quantity')::integer), 0)::bigint,
      coalesce(bool_or((x.value->>'is_morning_rush')::boolean), false)
    into v_subtotal, v_is_morning
    from jsonb_array_elements(v_lines) x
    where (x.value->>'business_id')::uuid = v_shop_id;

    -- The business row is already locked by the cart/product loop above.
    -- Serialize all Morning Rush checkouts for this shop, then count within
    -- the Lagos calendar day. This is the authoritative cap check; the API
    -- pre-check is only a user-friendly early rejection.
    if v_is_morning then
      select morning_max_orders into v_morning_max_orders
      from public.businesses
      where id = v_shop_id;

      if v_morning_max_orders is not null then
        v_lagos_day_start :=
          date_trunc('day', now() at time zone 'Africa/Lagos') at time zone 'Africa/Lagos';

        select count(*)::integer into v_morning_order_count
        from public.orders
        where business_id = v_shop_id
          and is_morning_rush = true
          and created_at >= v_lagos_day_start
          and status not in ('rejected', 'cancelled');

        if v_morning_order_count >= v_morning_max_orders then
          raise exception using
            message = 'CHECKOUT_MORNING_LIMIT: this shop has reached its Morning Rush order limit for today',
            errcode = 'P0001';
        end if;
      end if;
    end if;

    v_delivery_fee := case when p_fulfilment = 'delivery' then v_base_fee else 0 end;

    v_code_bytes := extensions.gen_random_bytes(4);
    v_delivery_code := (100000 + ((get_byte(v_code_bytes, 0)::bigint * 16777216) +
      (get_byte(v_code_bytes, 1)::bigint * 65536) +
      (get_byte(v_code_bytes, 2)::bigint * 256) +
      get_byte(v_code_bytes, 3)::bigint) % 900000)::text;

    insert into public.orders(
      customer_id, business_id, fulfilment, delivery_address, scheduled_for,
      is_morning_rush, subtotal_kobo, delivery_fee_kobo, total_kobo, delivery_code
    ) values (
      p_customer_id, v_shop_id, p_fulfilment::public.fulfil_type,
      case when p_fulfilment = 'delivery' then p_delivery_address else null end,
      p_scheduled_for, v_is_morning, v_subtotal, v_delivery_fee,
      v_subtotal + v_delivery_fee,
      v_delivery_code
    ) returning * into v_order;

    insert into public.order_items(order_id, product_id, name, unit_price_kobo, quantity)
    select v_order.id, (x.value->>'product_id')::uuid,
           x.value->>'name', (x.value->>'unit_price_kobo')::bigint,
           (x.value->>'quantity')::integer
    from jsonb_array_elements(v_lines) x
    where (x.value->>'business_id')::uuid = v_shop_id;

    if p_visitor_key is not null then
      for v_product_id in
        select (x.value->>'product_id')::uuid
        from jsonb_array_elements(v_lines) x
        where (x.value->>'business_id')::uuid = v_shop_id
          and (x.value->>'discount_percent')::integer > 0
      loop
        if exists (
          select 1 from public.promotion_events
          where product_id = v_product_id and visitor_key = p_visitor_key
            and event_type in ('click', 'add_to_cart')
            and created_at >= now() - interval '7 days'
        ) then
          insert into public.promotion_events(
            business_id, product_id, visitor_key, event_type, order_id
          ) values (
            v_shop_id, v_product_id, p_visitor_key, 'purchase', v_order.id
          ) on conflict (product_id, order_id)
            where event_type = 'purchase' and order_id is not null
            do nothing;
        end if;
      end loop;
    end if;

    -- Re-read the row because the morning-packaging BEFORE INSERT trigger can
    -- add packaging fees and recalculate total_kobo.
    select * into v_order from public.orders where id = v_order.id;
    v_orders := v_orders || jsonb_build_array(jsonb_build_object(
      'id', v_order.id,
      'status', v_order.status,
      'total_kobo', v_order.total_kobo,
      'business_id', v_order.business_id,
      'payment_status', v_order.payment_status,
      'credit_applied_kobo', v_order.credit_applied_kobo
    ));
  end loop;

  -- Remove only the cart lines included in this transaction.
  delete from public.shopping_cart_items c
  using jsonb_array_elements(v_lines) x
  where c.customer_id = p_customer_id
    and c.product_id = (x.value->>'product_id')::uuid;

  v_response := jsonb_build_object(
    'orders', v_orders,
    'message', 'Order placed. Payment comes in a later step.',
    'replayed', false
  );
  update public.shopping_checkout_requests
  set response = v_response
  where id = v_request_id;

  return v_response;
end;
$function$;

revoke all on function public.create_shopping_checkout(uuid, text, text, timestamptz, uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.create_shopping_checkout(uuid, text, text, timestamptz, uuid, uuid)
  to service_role;

commit;
