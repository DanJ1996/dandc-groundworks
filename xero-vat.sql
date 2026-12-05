-- ==================================================================
-- D&C Site Office — Xero ex-VAT figures + due dates
-- Paste this WHOLE file into Supabase → SQL Editor → New query → Run.
-- Safe to re-run. Then redeploy the xero-sync function (see below).
--
-- Why: Xero invoice totals include VAT, but jobs are priced ex VAT, so a
-- £5,000 job billed £6,000 inc VAT looked over-invoiced. These columns let
-- the office use the ex-VAT figure, and show Xero invoices that are overdue.
-- ==================================================================
alter table public.xero_status add column if not exists sub_total numeric;
alter table public.xero_status add column if not exists due_date date;
-- Redeploy the function afterwards (from a computer with the Supabase CLI):
--   supabase functions deploy xero-sync
