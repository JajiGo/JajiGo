'use strict';

const { z } = require('zod');

const businessSchema = z.object({
  marketplace: z.enum(['shopping', 'services']),
  name: z.string().min(2).max(120),
  business_type_id: z.number().int().positive().optional(),
  custom_type: z.string().trim().min(1).max(80).optional(),
  description: z.string().max(1000).optional(),
  phone: z.string().max(20).optional(),
  email: z.string().email().optional(),
  address: z.string().max(300).optional(),
  service_area: z.string().max(200).optional(),
  opening_hours: z.record(z.string(), z.any()).optional(),
  offers_delivery: z.boolean().optional(),
  on_site_service: z.boolean().optional(),
}).superRefine((business, ctx) => {
  if (!business.business_type_id && !business.custom_type) {
    ctx.addIssue({
      code: 'custom',
      path: ['business_type_id'],
      message: 'Please choose a business category',
    });
  }

  if (business.business_type_id && business.custom_type) {
    ctx.addIssue({
      code: 'custom',
      path: ['custom_type'],
      message: 'Choose either a registered category or a custom category, not both',
    });
  }
});

module.exports = businessSchema;
