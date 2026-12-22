-- ==================================================================
-- D&C Site Office — MONDAY MORNING WEEK SUMMARY (phone alert)
-- Paste this WHOLE file into Supabase → SQL Editor → New query → Run.
-- Safe to re-run. Needs office-push.sql and office-reminder-push.sql
-- run first (push_send + push_subs + app_secrets) — the same set-up
-- the schedule and reminder alerts already use.
--
-- What it does: every Monday at 7am (UK time) each director gets one
-- phone notification with last week's headline numbers, e.g.
--   "Last week: 3 quotes sent £24k · 1 won £8k · £4.8k paid in · £31k owed"
-- Tapping it opens the Week summary page in the Site Office, which has
-- the full breakdown (and what's coming up in the next 7 days).
-- ==================================================================

create extension if not exists pg_cron;
create extension if not exists pg_net;

-- weeks already sent (so a re-run or a second cron tick never doubles up)
create table if not exists public.weekly_summary_sent (
  week    date primary key,
  sent_at timestamptz not null default now()
);
alter table public.weekly_summary_sent enable row level security;
revoke all on public.weekly_summary_sent from anon, authenticated;

-- short money: £850 / £4.8k / £24k
create or replace function public.ws_money(v numeric)
returns text language sql immutable as $$
  select case
    when coalesce(v,0) >= 10000 then '£' || round(v/1000)::text || 'k'
    when coalesce(v,0) >= 1000  then '£' || trim(to_char(v/1000, 'FM990.0')) || 'k'
    else '£' || round(coalesce(v,0))::text end
$$;

-- p_force: send now whatever the day/time (for a test from the SQL editor)
-- p_this_week: Monday to today instead of last week (a resend "so far this week"; nothing recorded)
drop function if exists public.weekly_summary_push(boolean);
create or replace function public.weekly_summary_push(p_force boolean default false, p_this_week boolean default false)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_local  timestamp := now() at time zone 'Europe/London';
  v_this   date := date_trunc('week', v_local)::date;      -- this Monday
  v_from   text := to_char(case when p_this_week then v_this else v_this - 7 end, 'YYYY-MM-DD');  -- Monday
  v_to     text := to_char(case when p_this_week then v_local::date else v_this - 1 end, 'YYYY-MM-DD'); -- Sunday / today
  n_sent int; v_sent numeric; n_won int; v_won numeric; n_lost int;
  v_paid numeric; v_owed numeric; v_late numeric; n_new int;
  parts text[] := '{}';
  v_body text;
begin
  if not p_force and not p_this_week then
    if extract(isodow from v_local) <> 1 or extract(hour from v_local) <> 7 then return 'not Monday 7am'; end if;
    if exists (select 1 from public.weekly_summary_sent where week = v_this) then return 'already sent'; end if;
  end if;

  -- every quote is logged as an enquiry in the app, so enquiries are the record.
  -- an enquiry's figure: its linked job's tender if it has one, else the enquiry value
  with q as (
    select d.data,
           coalesce(nullif((select (p.data->>'tender')::numeric from public.office_docs p
                              where p.collection = 'projects' and p.doc_id = d.data->>'projectId'
                                and coalesce(p.data->>'tender','') ~ '^[0-9.]+$'), 0),
                    case when coalesce(d.data->>'value','') ~ '^[0-9.]+$' then (d.data->>'value')::numeric end, 0) as val,
           -- sent date: when it was marked sent in the app, else the date of the Xero quote it's linked to
           coalesce(nullif(d.data->>'quotedAt',''),
                    (select x.date::text from public.xero_status x where x.ref = d.data->>'xeroQuote' limit 1)) as sent_on
      from public.office_docs d where d.collection = 'quotes'
  )
  select
    count(*) filter (where coalesce(data->>'status','') <> 'New' and left(sent_on,10) between v_from and v_to),
    coalesce(sum(val) filter (where coalesce(data->>'status','') <> 'New' and left(sent_on,10) between v_from and v_to),0),
    count(*) filter (where data->>'status'='Won'  and left(data->>'decidedAt',10) between v_from and v_to),
    coalesce(sum(val) filter (where data->>'status'='Won' and left(data->>'decidedAt',10) between v_from and v_to),0),
    count(*) filter (where data->>'status'='Lost' and left(data->>'decidedAt',10) between v_from and v_to),
    count(*) filter (where left(data->>'received',10) between v_from and v_to)
  into n_sent, v_sent, n_won, v_won, n_lost, n_new from q;

  select coalesce(sum(coalesce(nullif(amount_paid,0), total)),0) into v_paid
    from public.xero_status where coalesce(kind,'invoice') = 'invoice' and upper(status)='PAID'
     and paid_date between v_from::date and v_to::date;
  select coalesce(sum(amount_due),0), coalesce(sum(amount_due) filter (where due_date < v_local::date),0) into v_owed, v_late
    from public.xero_status where coalesce(kind,'invoice') = 'invoice' and upper(status) in ('AUTHORISED','SUBMITTED') and amount_due > 0
      -- invoices marked "Not owed" in the office don't count
      and not exists (select 1 from public.office_docs c where c.collection = 'xero_cleared' and c.data->>'ref' = xero_status.ref);

  parts := parts || (n_sent || ' quote' || case when n_sent=1 then '' else 's' end || ' sent' || case when v_sent>0 then ' ' || ws_money(v_sent) else '' end);
  if n_won > 0 then parts := parts || (n_won || ' won ' || ws_money(v_won)); end if;
  if n_lost > 0 then parts := parts || (n_lost || ' lost'); end if;
  parts := parts || (ws_money(v_paid) || ' paid in');
  parts := parts || (ws_money(v_owed) || ' owed' || case when v_late>0 then ' (' || ws_money(v_late) || ' overdue)' else '' end);
  if n_new > 0 then parts := parts || (n_new || ' new enquir' || case when n_new=1 then 'y' else 'ies' end); end if;
  v_body := case when p_this_week then 'This week so far: ' else 'Last week: ' end || array_to_string(parts, ' · ') || '. Tap for the full summary.';

  if not p_this_week then insert into public.weekly_summary_sent(week) values (v_this) on conflict do nothing; end if;
  -- p_only null = every director with alerts on
  perform public.push_send('📊 Your week', v_body, 'week-' || v_this::text, null, 'office.html#summary');
  return v_body;
end $$;
revoke all on function public.weekly_summary_push(boolean, boolean) from public, anon, authenticated;

-- Runs at 5 past every hour on Mondays; the function only sends at 7am UK time
-- (so it's right in both GMT and BST) and only once a week.
do $$ begin
  perform cron.unschedule('weekly-summary');
exception when others then null;
end $$;
select cron.schedule('weekly-summary', '5 * * * 1', $$select public.weekly_summary_push()$$);

-- To test it now (sends to your phone straight away), run:
--   select public.weekly_summary_push(true);
-- This week so far (Monday to today):
--   select public.weekly_summary_push(true, true);
