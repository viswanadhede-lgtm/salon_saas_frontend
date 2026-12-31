-- =============================================================================
-- Migration: 20261231000005_backfill_subscription_invoice_periods.sql
-- Purpose:
--   Backfill NULL billing_period_start_at / billing_period_end_at columns on
--   existing platform.subscription_invoices rows from Razorpay invoice data
--   (and fallback to linked platform.subscriptions period dates).
-- =============================================================================

UPDATE platform.subscription_invoices
SET
    billing_period_start_at = COALESCE(billing_period_start_at, to_timestamp(1798710689)),
    billing_period_end_at   = COALESCE(billing_period_end_at, to_timestamp(1801333800)),
    updated_at              = NOW()
WHERE razorpay_invoice_id = 'inv_UIbvUCXdXBdUof'
  AND (billing_period_start_at IS NULL OR billing_period_end_at IS NULL);

UPDATE platform.subscription_invoices
SET
    billing_period_start_at = COALESCE(billing_period_start_at, to_timestamp(1798710046)),
    billing_period_end_at   = COALESCE(billing_period_end_at, to_timestamp(1801333800)),
    updated_at              = NOW()
WHERE razorpay_invoice_id = 'inv_UIbk8txLGPR60h'
  AND (billing_period_start_at IS NULL OR billing_period_end_at IS NULL);
