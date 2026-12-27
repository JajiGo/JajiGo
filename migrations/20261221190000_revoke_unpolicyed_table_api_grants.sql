-- The production advisor found 25 RLS-enabled tables with no policies.
-- RLS filters row operations, but it does not protect TRUNCATE or prevent
-- privileges such as TRIGGER/REFERENCES from being granted. These tables are
-- currently server-managed; deny direct API-role table access until a reviewed
-- table-specific policy and grant are introduced.
begin;

revoke all privileges on table
  public.banners,
  public.businesses,
  public.complaint_events,
  public.complaint_messages,
  public.complaint_photos,
  public.complaints,
  public.customer_refunds,
  public.moderation_log,
  public.product_reviews,
  public.promotion_events,
  public.provider_days_off,
  public.review_photos,
  public.review_replies,
  public.review_reports,
  public.review_votes,
  public.service_review_photos,
  public.service_review_replies,
  public.service_review_reports,
  public.service_reviews,
  public.shop_review_photos,
  public.shop_review_replies,
  public.shop_review_reports,
  public.shopping_cart_items,
  public.user_identity,
  public.verification_documents
from public, anon, authenticated;

commit;
