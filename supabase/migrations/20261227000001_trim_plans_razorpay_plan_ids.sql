-- =============================================================================
-- Migration: 20261227000001_trim_plans_razorpay_plan_ids.sql
-- Purpose  : Trim accidental leading/trailing whitespace on Razorpay plan IDs
--            in platform.plans (ADVANCE monthly had leading space, PRO monthly
--            had trailing space).
-- =============================================================================

BEGIN;

UPDATE platform.plans
SET
    razorpay_plan_id_monthly = BTRIM(razorpay_plan_id_monthly),
    razorpay_plan_id_yearly  = BTRIM(razorpay_plan_id_yearly)
WHERE
    (razorpay_plan_id_monthly IS NOT NULL AND razorpay_plan_id_monthly <> BTRIM(razorpay_plan_id_monthly))
    OR (razorpay_plan_id_yearly IS NOT NULL AND razorpay_plan_id_yearly <> BTRIM(razorpay_plan_id_yearly));

COMMIT;
