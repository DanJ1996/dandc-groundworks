-- ==================================================================
-- D&C Site Office — SITE VISIT PHONE REMINDERS (web push, app closed)
-- Paste this WHOLE file into Supabase → SQL Editor → New query → Run.
-- Safe to re-run. Needs office-push.sql / office-reminder-push.sql run
-- first (push_send + push_subs + app_secrets) — the same set-up the
-- reminder alerts already use.
--
-- What it does: for every site visit booked with a date AND a time
-- (on an enquiry or a job), the directors get two phone alerts:
--   • the day before at 6pm   — "Tomorrow 10:30 · Mrs Patel · Driveway · 12 Oak Lane"
--   • on the day at 7am       — "Today 10:30 · …"  (or 1 hour before, if the visit is before 8am)
-- If "Who's going" names Dan or Chris, only they get it; otherwise both do.
-- Nothing is sent for visits marked done, enquiries Won/Lost, or jobs Complete.
-- Moving the visit to a new date/time arms both alerts again.
-- ==================================================================

create extension if not exists pg_cron;
create extension if not exists pg_net;

-- Which visit alerts have been sent (key includes the date+time, so a rebooked visit alerts again).
create table if not exists public.visit_pushed (
  doc_id  text not null,
  kind    text not null,           -- 'eve' (day before) / 'day' (on the day)
  slot    text not null,           -- visitDate + ' ' + visitTime it was sent for
  sent_at timestamptz not null default now(),
  primary key (doc_id, kind, slot)
);
alter table public.visit_pushed enable row level security;
revoke all on public.visit_pushed from anon, authenticated;

create or replace function public.push_visit_reminders()
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  v_now  timestamp := (now() at time zone 'Europe/London')::timestamp(0);
  r      record;
  u      record;
  v_at   timestamp;     -- visit start, UK local
  v_eve  timestamp;     -- 6pm the day before
  v_day  timestamp;     -- 7am on the day, or 1 hour before if earlier
  v_kind text;
  v_slot text;
  v_body text;
  v_by   text;
  hit    int;
  n      int := 0;
begin
  for r in
    select d.doc_id, d.collection, d.data
      from public.office_docs d
     where d.collection in ('quotes','projects')
       and coalesce(d.data->>'visitDate','') ~ '^\d{4}-\d{2}-\d{2}$'
       and coalesce(d.data->>'visitTime','') ~ '^\d{1,2}:\d{2}'
       and coalesce(d.data->>'visitDone','') not in ('true','1')
       and coalesce(d.data->>'binned','') not in ('true','1')
       and case when d.collection = 'quotes'
                then coalesce(d.data->>'status','') not in ('Won','Lost')
                else coalesce(d.data->>'status','') <> 'Complete' end
       -- only look at visits from yesterday to the day after tomorrow
       and d.data->>'visitDate' between to_char(v_now - interval '1 day','YYYY-MM-DD') and to_char(v_now + interval '2 days','YYYY-MM-DD')
  loop
    v_slot := (r.data->>'visitDate') || ' ' || left(r.data->>'visitTime', 5);
    begin
      v_at  := (r.data->>'visitDate' || ' ' || left(r.data->>'visitTime', 5))::timestamp;
      v_eve := (r.data->>'visitDate')::date - 1 + time '18:00';
      v_day := least((r.data->>'visitDate')::date + time '07:00', v_at - interval '1 hour');
    exception when others then continue;   -- a badly typed date/time: skip it, don't stop the rest
    end;

    v_kind := null;
    if v_now >= v_day and v_now < v_at then v_kind := 'day';
    elsif v_now >= v_eve and v_now < (r.data->>'visitDate')::date then v_kind := 'eve';
    end if;
    continue when v_kind is null;
    continue when exists (select 1 from public.visit_pushed p
                           where p.doc_id = r.doc_id and p.kind = v_kind and p.slot = v_slot);
    insert into public.visit_pushed(doc_id, kind, slot) values (r.doc_id, v_kind, v_slot) on conflict do nothing;

    -- "Tomorrow 10:30 · Mrs Patel · Driveway · 12 Oak Lane · Chris going"
    v_body := case v_kind when 'day' then 'Today ' else 'Tomorrow ' end || left(r.data->>'visitTime', 5)
      || ' · ' || coalesce(nullif(case when r.collection = 'quotes' then r.data->>'client' else r.data->>'name' end, ''), 'Site visit')
      || coalesce(' · ' || nullif(case when r.collection = 'quotes' then r.data->>'job' else r.data->>'client' end, ''), '')
      || coalesce(' · ' || nullif(r.data->>'site', ''), '')
      || coalesce(' · ' || nullif(r.data->>'visitBy', '') || ' going', '');

    -- Who to tell: the director(s) named in "Who's going", else both directors.
    v_by := coalesce(r.data->>'visitBy', '');
    hit := 0;
    if v_by ~* '\m(chris|dan|daniel)\M' then
      for u in
        select id from public.profiles
         where role = 'director'
           and ((v_by ~* '\mchris' and coalesce(full_name,'') ~* 'chris')
             or (v_by ~* '\m(dan|daniel)\M' and coalesce(full_name,'') ~* '\mdan' and coalesce(full_name,'') !~* 'chris'))
      loop
        perform public.push_send('📍 Site visit', v_body, 'visit-' || r.doc_id || '-' || v_kind, u.id, 'office.html#schedule');
        hit := hit + 1;
      end loop;
    end if;
    if hit = 0 then
      perform public.push_send('📍 Site visit', v_body, 'visit-' || r.doc_id || '-' || v_kind, null, 'office.html#schedule');
    end if;
    n := n + 1;
  end loop;
  delete from public.visit_pushed where sent_at < now() - interval '60 days';
  return n;
end $$;
revoke all on function public.push_visit_reminders() from public, anon, authenticated;

-- Check once a minute.
do $$ begin
  perform cron.unschedule('visit-push');
exception when others then null;
end $$;
select cron.schedule('visit-push', '* * * * *', $$select public.push_visit_reminders()$$);

-- To see what it would do right now without waiting, run:
--   select public.push_visit_reminders();
