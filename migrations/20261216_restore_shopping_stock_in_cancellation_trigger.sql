-- Restore Shopping inventory inside the same transaction as cancellation/rejection.
-- This prevents partial stock restoration and survives an application process crash.
create or replace function public.restore_shopping_order_stock()
returns trigger
language plpgsql
security definer
set search_path = public
as $function$
begin
  if new.status in ('cancelled', 'rejected')
     and old.status in ('pending', 'accepted', 'preparing') then
    update public.products p
    set stock = p.stock + x.quantity
    from (
      select product_id, sum(quantity)::integer as quantity
      from public.order_items
      where order_id = new.id and product_id is not null
      group by product_id
    ) x
    where p.id = x.product_id;
  end if;
  return new;
end;
$function$;

drop trigger if exists orders_restore_stock_trg on public.orders;
create trigger orders_restore_stock_trg
after update of status on public.orders
for each row
execute function public.restore_shopping_order_stock();

revoke all on function public.restore_shopping_order_stock() from public, anon, authenticated, service_role;
