'use strict';

/**
 * Resolve the business a signed-in owner is managing.
 *
 * Mount after verified authentication middleware. The owner id always comes
 * from req.user, never from browser input.
 *
 * Requests may select a business using x-business-id (preferred), or the
 * legacy business_id body/query field. If no id is supplied, legacy
 * single-business accounts continue to work. Multiple matches return 409.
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

        const requestedId = String(
          req.get('x-business-id') ||
          req.body?.business_id ||
          req.query?.business_id ||
          ''
        ).trim();

        let query = supabase
          .from('businesses')
          .select('id, owner_id, marketplace, name, verification')
          .eq('owner_id', ownerId);

        if (marketplace) query = query.eq('marketplace', marketplace);
        if (requestedId) query = query.eq('id', requestedId);

        const { data, error } = await query
          .order('created_at', { ascending: true })
          .limit(100);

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
            businesses: businesses.map(({ id, name, marketplace, verification }) => ({
              id, name, marketplace, verification
            }))
          });
        }

        const business = businesses[0];
        if (marketplace && business.marketplace !== marketplace) {
          return res.status(403).json({
            error: 'This business is not available in this dashboard'
          });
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
