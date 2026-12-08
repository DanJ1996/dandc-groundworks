-- ==================================================================
-- D&C Site Office — CREW REMINDERS + "WHERE AM I TOMORROW" PHONE ALERTS
-- Paste this WHOLE file into Supabase → SQL Editor → New query → Run.
-- Safe to re-run. Run office-push.sql and office-crew-alerts.sql FIRST
-- (they make push_subs, app_secrets and the push sender settings).
-- After running this, redeploy the "schedule-notify" edge function with
-- the updated code (supabase/functions/schedule-notify/index.ts) — the
-- new alerts go to the lads, which the old version can't do.
--
-- What it does:
--   1) Crew reminders. Directors set a reminder for one lad (e.g. Luca's
--      dumper test next Friday) or the whole crew, on the Holidays tab.
--      Rows live in office_docs, collection 'crew_notices', doc_id
--      '<lad's user id>__<id>' or 'all__<id>'. Each lad can READ only his
--      own + whole-crew ones, and tap "Got it" (saved as his own row in
--      'crew_notice_acks', doc_id '<his user id>__<notice doc_id>').
--   2) The lad(s) get a phone ping the moment a reminder is added, plus
--      (as picked) one at 7:30pm the evening before and/or 7am on the day.
--   3) Every evening at 7:30pm: each lad gets "where you're working
--      tomorrow" (job + address) from his gang's jobs on the schedule,
--      and the hire driver gets tomorrow's deliveries / collections.
--   4) Lads can turn phone alerts on in their own app (push_subs).
-- ==================================================================

create extension if not exists pg_cron;
create extension if not exists pg_net;

-- 1) READ: a lad sees only reminders addressed to him or to the whole crew.
--    (Directors already have full access through office_docs_all.)
drop policy if exists office_docs_crew_read_notices on public.office_docs;
create policy office_docs_crew_read_notices on public.office_docs
  for select to authenticated
  using (collection = 'crew_notices'
         and split_part(doc_id, '__', 1) in (auth.uid()::text, 'all'));

-- 2) "Got it" — a lad reads/writes ONLY his own acknowledgement rows.
drop policy if exists office_docs_crew_notice_acks on public.office_docs;
create policy office_docs_crew_notice_acks on public.office_docs
  for all to authenticated
  using (collection = 'crew_notice_acks' and split_part(doc_id, '__', 1) = auth.uid()::text)
  with check (collection = 'crew_notice_acks' and split_part(doc_id, '__', 1) = auth.uid()::text);

-- 3) Lads can switch phone alerts on: save/remove their OWN phone only.
--    (The existing push_subs_own policy stays for directors.)
drop policy if exists push_subs_crew_own on public.push_subs;
create policy push_subs_crew_own on public.push_subs for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

-- 4) Send one alert to a LIST of people (any role). Never blocks a save.
--    p_actor (default: whoever is signed in) is never pinged by their own change.
create or replace function public.push_send_to(
  p_title text, p_body text, p_tag text, p_targets uuid[],
  p_url text default 'office.html', p_actor uuid default auth.uid())
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_url    text := (select value from public.app_secrets where key = 'push_url');
  v_secret text := (select value from public.app_secrets where key = 'push_secret');
begin
  if v_url is null or v_secret is null then return; end if;
  if p_targets is null or cardinality(p_targets) = 0 then return; end if;
  perform net.http_post(
    url     := v_url,
    headers := jsonb_build_object('Content-Type','application/json','x-hook-secret',v_secret),
    body    := jsonb_build_object('title',p_title,'body',p_body,'tag',p_tag,
                                  'actor',p_actor,'targets',to_jsonb(p_targets),'url',p_url,
                                  -- nil "only" = an older sender that ignores targets reaches nobody, never the directors
                                  'only','00000000-0000-0000-0000-000000000000')
  );
exception when others then
  raise warning 'push_send_to failed: %', sqlerrm;
end $$;
revoke all on function public.push_send_to(text,text,text,uuid[],text,uuid) from public, anon, authenticated;

-- Who a reminder is for: 'all__…' = every non-director, else the user id before '__'.
create or replace function public.crew_notice_targets(p_doc_id text)
returns uuid[]
language sql stable security definer set search_path = public as $$
  select case
    when split_part(p_doc_id,'__',1) = 'all' then
      coalesce((select array_agg(id) from public.profiles where coalesce(role,'') <> 'director'), '{}'::uuid[])
    when split_part(p_doc_id,'__',1) ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      array[split_part(p_doc_id,'__',1)::uuid]
    else '{}'::uuid[] end
$$;
revoke all on function public.crew_notice_targets(text) from public, anon, authenticated;

-- "Mon 14 Dec · 09:00"
create or replace function public.crew_notice_when(n jsonb)
returns text language sql immutable as $$
  select public.push_sched_fmt(n->>'date') || coalesce(' · ' || nullif(trim(n->>'time'),''), '')
$$;

-- "Send me a test" button in the lads' app (to their own phone only).
create or replace function public.crew_push_test()
returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  perform public.push_send_to('D&C Groundworks','Alerts are working on this phone 👍','test',
                              array[auth.uid()],'office.html',null);
end $$;
revoke all on function public.crew_push_test() from public, anon;
grant execute on function public.crew_push_test() to authenticated;

-- Directors: which people have phone alerts switched on (ids only).
create or replace function public.crew_push_users()
returns setof uuid
language sql stable security definer set search_path = public as $$
  select distinct user_id from public.push_subs where public.is_director()
$$;
revoke all on function public.crew_push_users() from public, anon;
grant execute on function public.crew_push_users() to authenticated;

-- 5) Ping the lad(s) the moment a director adds a reminder.
create or replace function public.push_on_crew_notice()
returns trigger
language plpgsql security definer set search_path = public as $$
declare
  n   jsonb := new.data;
  who text  := coalesce(nullif(trim(n->>'by'),''),
                        (select split_part(full_name,' ',1) from public.profiles where id = auth.uid()),
                        'the office');
begin
  perform public.push_send_to(
    'New reminder from ' || who,
    coalesce(n->>'text','Reminder') || E'\n' || public.crew_notice_when(n),
    'notice-' || new.doc_id,
    public.crew_notice_targets(new.doc_id),
    'office.html');
  return new;
exception when others then
  raise warning 'push_on_crew_notice failed: %', sqlerrm;
  return new;
end $$;

drop trigger if exists office_docs_crew_notice_push on public.office_docs;
create trigger office_docs_crew_notice_push
  after insert on public.office_docs
  for each row
  when (new.collection = 'crew_notices')
  execute function public.push_on_crew_notice();

-- 6) Remembers what the clock has already sent, so nothing pings twice.
create table if not exists public.crew_push_log (
  key     text primary key,
  sent_at timestamptz not null default now()
);
alter table public.crew_push_log enable row level security;
revoke all on public.crew_push_log from anon, authenticated;

-- True the first time a key is seen (then it's logged).
create or replace function public.crew_push_once(p_key text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  insert into public.crew_push_log(key) values (p_key) on conflict do nothing;
  return found;
end $$;
revoke all on function public.crew_push_once(text) from public, anon, authenticated;

-- 7) The clock. Runs every half hour; does its work at 7:00am and 7:30pm UK time
--    (works out GMT/BST itself). p_hour/p_today are only for testing.
create or replace function public.crew_notices_tick(p_hour int default null, p_today date default null)
returns int
language plpgsql security definer set search_path = public as $$
declare
  v_local timestamp := now() at time zone 'Europe/London';
  v_hour  int  := coalesce(p_hour, extract(hour from v_local)::int);
  v_min   int  := case when p_hour is null then extract(minute from v_local)::int when p_hour = 7 then 0 else 30 end;
  v_today date := coalesce(p_today, v_local::date);
  v_tom   date := v_today + 1;
  t       text := v_tom::text;
  r       record;
  n       int := 0;
begin
  -- 7am: reminders for TODAY (notify = morning / both)
  if v_hour = 7 and v_min < 30 then
    for r in
      select doc_id, data from public.office_docs
       where collection = 'crew_notices' and data->>'date' = v_today::text
         and coalesce(data->>'notify','day_before') in ('morning','both')
    loop
      if public.crew_push_once('am:' || r.doc_id || ':' || v_today) then
        perform public.push_send_to('Today: ' || coalesce(r.data->>'text','Reminder'),
          'Reminder from ' || coalesce(nullif(r.data->>'by',''),'the office')
            || coalesce(' · ' || nullif(trim(r.data->>'time'),''), ''),
          'notice-am-' || r.doc_id, public.crew_notice_targets(r.doc_id), 'office.html', null);
        n := n + 1;
      end if;
    end loop;
  end if;

  if not (v_hour = 19 and v_min >= 30) then return n; end if;

  -- 7:30pm: reminders for TOMORROW (notify = day_before / both)
  for r in
    select doc_id, data from public.office_docs
     where collection = 'crew_notices' and data->>'date' = t
       and coalesce(data->>'notify','day_before') in ('day_before','both')
  loop
    if public.crew_push_once('pm:' || r.doc_id || ':' || t) then
      perform public.push_send_to('Tomorrow: ' || coalesce(r.data->>'text','Reminder'),
        public.crew_notice_when(r.data) || ' · reminder from ' || coalesce(nullif(r.data->>'by',''),'the office'),
        'notice-pm-' || r.doc_id, public.crew_notice_targets(r.doc_id), 'office.html', null);
      n := n + 1;
    end if;
  end loop;

  -- 7:30pm: where each lad is working tomorrow (weekdays only). A lad is matched
  -- to his gang by his name on the Team tab = his login name (any case).
  if extract(isodow from v_tom) <= 5 then
    for r in
      with lads as (
        select distinct on (p.id) p.id, e.data->>'gang' as gang, p.full_name
          from public.profiles p
          join public.office_docs e
            on e.collection = 'employees'
           and lower(trim(e.data->>'name')) = lower(trim(p.full_name))
         where coalesce(p.role,'') <> 'director'
           and coalesce(trim(p.full_name),'') <> ''
           and coalesce(e.data->>'active','') <> 'false'
           and coalesce(e.data->>'gang','') <> ''
      ),
      work as (
        -- jobs on the schedule (main dates)
        select pr.data->>'gang' as gang, coalesce(nullif(pr.data->>'name',''),'Job') as what,
               pr.data->>'site' as site, '' as tm
          from public.office_docs pr
         where pr.collection = 'projects'
           and coalesce(pr.data->>'binned','') in ('','false','0')
           and coalesce(pr.data->>'status','') <> 'Complete'   -- same jobs the schedule shows
           and pr.data->>'startDate' <= t
           and (case when coalesce(pr.data->>'endDate','') >= pr.data->>'startDate'
                     then pr.data->>'endDate' else pr.data->>'startDate' end) >= t
        union all
        -- return visits to a job
        select pr.data->>'gang', coalesce(nullif(pr.data->>'name',''),'Job'), pr.data->>'site', ''
          from public.office_docs pr,
               jsonb_array_elements(case when jsonb_typeof(pr.data->'visits') = 'array'
                                         then pr.data->'visits' else '[]'::jsonb end) v
         where pr.collection = 'projects'
           and coalesce(pr.data->>'binned','') in ('','false','0')
           and coalesce(pr.data->>'status','') <> 'Complete'
           and v->>'from' <= t
           and (case when coalesce(v->>'to','') >= v->>'from' then v->>'to' else v->>'from' end) >= t
        union all
        -- diary items given to a gang
        select ev.data->>'gang', coalesce(nullif(ev.data->>'title',''),'Diary'), ev.data->>'site',
               coalesce(ev.data->>'time','')
          from public.office_docs ev
         where ev.collection = 'events'
           and ev.data->>'from' <= t
           and (case when coalesce(ev.data->>'to','') >= ev.data->>'from' then ev.data->>'to' else ev.data->>'from' end) >= t
      )
      select l.id,
             string_agg(distinct
               w.what || coalesce(' · ' || nullif(trim(w.tm),''), '') || coalesce(E'\n' || nullif(trim(w.site),''), ''),
               E'\n') as body,
             count(distinct w.what) as jobs,
             min(w.what) as first_job
        from lads l
        join work w on w.gang = l.gang
       -- not if he's booked off all day tomorrow
       where not exists (
         select 1 from public.office_docs h
          where h.collection = 'holidays'
            and h.data->>'status' = 'approved'
            and coalesce(trim(h.data->>'time'),'') = ''
            and (h.data->>'uid' = l.id::text or lower(trim(h.data->>'name')) = lower(trim(l.full_name)))
            and h.data->>'from' <= t
            and (case when coalesce(h.data->>'to','') >= h.data->>'from' then h.data->>'to' else h.data->>'from' end) >= t)
       group by l.id
    loop
      if public.crew_push_once('where:' || r.id || ':' || t) then
        perform public.push_send_to(
          'Tomorrow (' || to_char(v_tom,'Dy DD Mon') || '): '
            || case when r.jobs > 1 then r.jobs || ' jobs' else r.first_job end,
          r.body, 'where-' || t, array[r.id], 'office.html', null);
        n := n + 1;
      end if;
    end loop;
  end if;

  -- 7:30pm: the hire driver's deliveries + collections for tomorrow (any day).
  for r in
    with hb as (
      select b.doc_id, b.data,
             (select string_agg(coalesce(nullif(i.data->>'name',''), nullif(l->>'itemName',''), 'Machine'), ', ')
                from jsonb_array_elements(
                       case when jsonb_typeof(b.data->'lines') = 'array' and jsonb_array_length(b.data->'lines') > 0
                            then b.data->'lines'
                            else jsonb_build_array(jsonb_build_object('item', b.data->>'item', 'itemName', b.data->>'itemName')) end) l
                left join public.office_docs i on i.collection = 'hire_items' and i.doc_id = l->>'item') as kit
        from public.office_docs b
       where b.collection = 'hire_bookings'
         and coalesce(b.data->>'driver','') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
         and coalesce(b.data->>'status','') <> 'returned'
    ),
    runs as (
      select data->>'driver' as driver, 1 as ord, coalesce(data->>'fromTime','') as tm,
             'Deliver' || coalesce(' ' || nullif(data->>'fromTime',''), '') || ': ' || coalesce(kit,'Hire')
               || coalesce(' · ' || nullif(data->>'customer',''), '') || coalesce(E'\n   ' || nullif(data->>'site',''), '') as line
        from hb
       where data->>'from' = t and coalesce(data->>'status','') <> 'out'
      union all
      select data->>'driver', 2, coalesce(data->>'toTime',''),
             'Collect' || coalesce(' ' || nullif(data->>'toTime',''), '') || ': ' || coalesce(kit,'Hire')
               || coalesce(' · ' || nullif(data->>'customer',''), '') || coalesce(E'\n   ' || nullif(data->>'site',''), '')
        from hb
       where coalesce(data->>'rolling','') <> 'true'
         and coalesce(nullif(data->>'collectDate',''), nullif(data->>'to',''), data->>'from') = t
    )
    select driver::uuid as id,
           string_agg(line, E'\n' order by ord, tm) as body,
           count(*) filter (where ord = 1) as dels,
           count(*) filter (where ord = 2) as cols
      from runs group by driver
  loop
    if public.crew_push_once('hire:' || r.id || ':' || t) then
      perform public.push_send_to(
        'Tomorrow: ' || concat_ws(' + ',
           case when r.dels > 0 then r.dels || ' deliver' || case when r.dels > 1 then 'ies' else 'y' end end,
           case when r.cols > 0 then r.cols || ' collection' || case when r.cols > 1 then 's' else '' end end),
        r.body, 'hire-run-' || t, array[r.id], 'office.html', null);
      n := n + 1;
    end if;
  end loop;

  delete from public.crew_push_log where sent_at < now() - interval '30 days';
  return n;
end $$;
revoke all on function public.crew_notices_tick(int, date) from public, anon, authenticated;

-- 8) Run the clock every half hour (it only acts at 7am and 7:30pm UK).
do $$ begin
  perform cron.unschedule('crew-notices');
exception when others then null;
end $$;
select cron.schedule('crew-notices', '0,30 * * * *', $$select public.crew_notices_tick()$$);
