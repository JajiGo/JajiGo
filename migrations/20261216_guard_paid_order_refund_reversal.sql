-- Refuse a paid-order cancellation if the seller's pending earnings cannot be reversed.
-- This keeps the order, stock, customer refund, commission record and seller wallet
-- in one all-or-nothing transaction instead of refunding while leaving seller funds behind.
create or replace function public.orders_cancel_money()
returns trigger
language plpgsql
security definer
set search_path = public
as $function$
declare
  cr commission_records;
  w uuid;
  sw uuid;
  pid uuid;
  reversed integer;
begin
  if new.status in ('cancelled', 'rejected') and old.status not in ('cancelled', 'rejected') then
    if new.payment_status = 'unpaid' then
      if new.credit_applied_kobo > 0 then
        w := customer_wallet_id(new.customer_id);
        update wallet_accounts
        set available_kobo = available_kobo + new.credit_applied_kobo
        where id = w;
        insert into wallet_transactions (wallet_id, kind, amount_kobo, note)
        values (w, 'credit_restored', new.credit_applied_kobo, 'Order cancelled before payment');
        update orders set credit_applied_kobo = 0 where id = new.id;
      end if;
    elsif new.payment_status = 'paid' then
      select * into cr
      from commission_records
      where order_id = new.id and not voided
      for update;

      -- A paid order without its commission/payment ownership record cannot
      -- prove who collected the funds or what seller balance must be reversed.
      -- Never mint a customer wallet refund from an incomplete financial record.
      if not found then
        raise exception using
          message = 'REFUND_REVERSAL_FAILED: paid order has no active commission record; financial reconciliation is required',
          errcode = 'P0001';
      end if;

      if found then
        pid := cr.payment_id;

        -- Do not create a customer wallet credit when the provider collected
        -- the original payment; that money must be refunded by the provider.
        if cr.mode::text <> 'jajigo_collects' then
          raise exception using
            message = 'REFUND_REVERSAL_FAILED: provider-collected payment requires provider refund confirmation; cancellation was rolled back',
            errcode = 'P0001';
        end if;

        -- Settled seller earnings have already left the pending balance.
        -- Never refund the customer until a separate, verified clawback has
        -- reversed the seller's available balance.
        if cr.settled then
          raise exception using
            message = 'REFUND_REVERSAL_FAILED: seller earnings are already settled; verified clawback is required before cancellation',
            errcode = 'P0001';
        end if;
        if cr.mode = 'jajigo_collects' and not cr.settled then
          select wa.id into sw
          from public.wallet_accounts wa
          join public.businesses b
            on b.id = cr.business_id
           and b.owner_id = wa.owner_id
          where wa.business_id = cr.business_id
          for update of wa;

          update wallet_accounts
          set pending_kobo = pending_kobo - cr.net_kobo
          where id = sw and pending_kobo >= cr.net_kobo;
          get diagnostics reversed = row_count;

          if reversed <> 1 then
            raise exception using
              message = 'REFUND_REVERSAL_FAILED: seller pending earnings could not be reversed; cancellation was rolled back',
              errcode = 'P0001';
          end if;

          insert into wallet_transactions (wallet_id, payment_id, kind, amount_kobo, note)
          values (sw, cr.payment_id, 'adjustment', -cr.net_kobo, 'Order cancelled and refunded to the customer');
        end if;

        update commission_records set voided = true where id = cr.id;
      end if;

      perform refund_to_wallet(
        new.customer_id, new.total_kobo, new.id, pid,
        'order_cancelled', coalesce(new.cancel_reason, 'Order cancelled')
      );
      -- Only the payment that actually settled is refunded here. Other
      -- initialized Paystack attempts may still be charged later; keep them
      -- settleable so settle_payment() can issue an idempotent late_payment
      -- wallet refund and audit entry when their verified webhook arrives.
      update payment_records set status = 'refunded'
      where order_id = new.id and status = 'success';
      update orders set payment_status = 'refunded' where id = new.id;
      insert into financial_audit_log (action, entity, entity_id, details)
      values (
        'order_refunded_to_wallet', 'orders', new.id::text,
        jsonb_build_object('amount', new.total_kobo)
      );
    end if;
  end if;

  return new;
end;
$function$;
