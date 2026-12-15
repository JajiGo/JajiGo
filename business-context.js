'use strict';

/**
 * Resolve the business a signed-in owner is managing.
 *
 * The caller must pass the authenticated user id from verified auth
 * middleware and the server-side Supabase client. Never trust a user id
 * supplied by the browser.
 *
 * Backwards compatibility:
 * - A request with x-business-id selects that exact owned business.
 * - A request without it succeeds only when the owner has exactly one
 *   business in the requested marketplace.
 * - Zero matches returns 404; multiple matches returns 409 and requires
 *   an explicit selection.
 */
function createBusinessContext({ supabase, logger = console } = {}) {
  if (!supabase || typeof supabase.from !== 'function') {
    throw new TypeError('createBusinessContext requires a Supabase client');
  }

  return function businessContext({ marketplace } = {}) {
    return async function resolveBusiness(req, res, next) {
      try {
        const ownerId = req.user && (req.user.id || req.user.user_id);
        if (!ownerId) {
          return res.status(401).json({ error: 'Authentication required' });
        }

        const requestedId = String(req.get('x-business-id') || req.body?.business_id || req.query?.business_id || '').trim();
        let query = supabase
          .from('businesses')
          .select('id, owner_id, marketplace, name, status')
          .eq('owner_id', ownerId);

        if (marketplace) query = query.eq('marketplace', marketplace);

        if (requestedId) {
          query = query.eq('id', requestedId);
        }

        const { data, error } = await query.order('created_at', { ascending: true }).limit(2);
        if (error) {
          logger.error?.('[business-context] lookup failed', error);
          return res.status(500).json({ error: 'Unable to load business' });
        }

        const businesses = data || [];
        if (businesses.length === 0) {
          return res.status(404).json({ error: 'Business not found or access denied' });
        }

        if (!requestedId && businesses.length > 1) {
          return res.status(409).json({
            error: 'BUSINESS_SELECTION_REQUIRED',
            message: 'Select which business you want to manage.',
            businesses: businesses.map(({ id, name, marketplace, status }) => ({
              id, name, marketplace, status
            }))
          });
        }

        const business = businesses[0];
        if (marketplace && business.marketplace !== marketplace) {
          return res.status(403).json({ error: 'This business is not available in this dashboard' });
        }

        req.business = business;
        req.businessId = business.id;
        return next();
      } catch (error) {
        logger.error?.('[business-context] unexpected error', error);
        return res.status(500).json({ error: 'Unable to resolve business context' });
      }
    };
  };
}

module.exports = { createBusinessContext };
