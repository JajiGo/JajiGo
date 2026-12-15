-- JajiGo multi-business migration.
-- IMPORTANT: apply only after all provider-facing API routes have been deployed
-- with authenticated business_id ownership checks and the release is smoke-tested.
-- A verified backup must exist before execution.
--
-- These are standalone unique indexes (not table constraints), so DROP INDEX
-- is required. Existing business IDs, foreign keys, primary keys, public IDs,
-- orders, bookings, wallets and reviews are preserved.
begin;

drop index if exists public.one_business_per_owner;
drop index if exists public.businesses_owner_id_marketplace_key;

commit;
