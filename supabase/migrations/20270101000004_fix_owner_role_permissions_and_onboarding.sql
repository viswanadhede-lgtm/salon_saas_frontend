-- ============================================================================
-- Migration: 20270101000004_fix_owner_role_permissions_and_onboarding.sql
-- Purpose: Normalize default Owner role_permissions rows to canonical ["ALL"]
--          so protected Owner roles never carry stale onboarding feature arrays.
-- ============================================================================
BEGIN;

UPDATE shared.role_permissions rp
SET permission_key = '["ALL"]',
    updated_at     = NOW()
FROM shared.roles r
WHERE r.role_id    = rp.role_id
  AND r.company_id = rp.company_id
  AND r.status    <> 'deleted'
  AND (LOWER(COALESCE(r.role_name, '')) = 'owner' OR r.is_default = true)
  AND COALESCE(rp.permission_key, '') <> '["ALL"]';

COMMIT;
