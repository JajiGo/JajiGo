-- JajiGo multi-business migration (REVIEWED; DO NOT RUN UNTIL APPLICATION CUTOVER)
-- Prerequisites:
-- 1. A verified, readable database backup exists.
-- 2. The application release that resolves every provider action by business_id
--    is deployed and smoke-tested.
-- 3. Confirm wallet and payout ownership semantics before enabling more than
--    one business in the same marketplace.
--
-- This migration only removes the two constraints that prevent one owner from
-- owning multiple businesses. It preserves primary keys, public_id uniqueness,
-- foreign keys, business IDs, and all existing business records.
begin;

alter table public.businesses
  drop constraint if exists one_business_per_owner;

alter table public.businesses
  drop constraint if exists businesses_owner_id_marketplace_key;

commit;
