'use strict';

async function isActiveBusinessCategory(db, marketplace, businessTypeId) {
  const { data, error } = await db.from('provider_business_types')
    .select('id')
    .eq('id', businessTypeId)
    .eq('marketplace', marketplace)
    .eq('is_active', true)
    .maybeSingle();

  if (error) throw error;
  return Boolean(data);
}

module.exports = { isActiveBusinessCategory };
