-- D&C Site Office: lets supplier bills from Xero keep their reference / line text
-- (often the delivery address), so the office can suggest which job a bill belongs to.
-- Paste into Supabase -> SQL Editor -> New query -> Run. Safe to re-run.
alter table public.xero_status add column if not exists note text;
notify pgrst, 'reload schema';
