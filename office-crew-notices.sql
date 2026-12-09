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
--      tomorrow" (job + address): his gang's jobs on the schedule, or the
--      jobs he's been picked for, or where the office has moved him for
--      that one day — and the hire driver gets tomorrow's deliveries /
--      collections.
--   4) Lads can turn phone alerts on in their own app (push_subs).
--   5) "My week" in the lads' app + pre-filled blank days on his hours:
--      crew_my_week() / crew_my_days() give the signed-in lad ONLY his own
--      bookings. Lads still can't read jobs or crew_moves.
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

-- 6b) WHO IS ON WHICH JOB, DAY BY DAY. Used by the 7:30pm alert and by the
--     lads' "My week" panel. A job's crew is the lads picked on the job
--     (projects data.crew = list of user ids); if none are picked, it's the
--     lads whose Team-tab gang = the job's gang (name on the Team tab = login
--     name, any case). A one-day move (collection 'crew_moves', doc_id
--     '<YYYY-MM-DD>__<user id>') replaces ALL his jobs that day: off = no job.

-- The lad's gang from the Team tab ('' if none / not on the Team tab).
create or replace function public.crew_gang_of(p_uid uuid)
returns text
language sql stable security definer set search_path = public as $$
  select coalesce((
    select e.data->>'gang'
      from public.profiles p
      join public.office_docs e
        on e.collection = 'employees'
       and lower(trim(e.data->>'name')) = lower(trim(p.full_name))
     where p.id = p_uid
       and coalesce(trim(p.full_name),'') <> ''
       and coalesce(e.data->>'active','') <> 'false'
       and coalesce(e.data->>'gang','') <> ''
     order by e.doc_id
     limit 1), '')
$$;
revoke all on function public.crew_gang_of(uuid) from public, anon, authenticated;

-- Is a job (main dates or any return visit) on day p_day ('YYYY-MM-DD')?
-- A blank or earlier end date means a one-day job / visit.
create or replace function public.crew_job_on_day(p_job jsonb, p_day text)
returns boolean
language sql immutable set search_path = public as $$
  select coalesce(p_job->>'startDate' <= p_day
          and (case when coalesce(p_job->>'endDate','') >= p_job->>'startDate'
                    then p_job->>'endDate' else p_job->>'startDate' end) >= p_day, false)
      or exists (
           select 1
             from jsonb_array_elements(case when jsonb_typeof(p_job->'visits') = 'array'
                                            then p_job->'visits' else '[]'::jsonb end) v
            where v->>'from' <= p_day
              and (case when coalesce(v->>'to','') >= v->>'from' then v->>'to' else v->>'from' end) >= p_day)
$$;
revoke all on function public.crew_job_on_day(jsonb, text) from public, anon, authenticated;

-- The jobs lad p_uid is on, on p_day. via = 'moved' (one-day move),
-- 'crew' (picked on the job) or 'gang' (his gang's job).
create or replace function public.crew_jobs_on(p_uid uuid, p_day date)
returns table(pid text, name text, site text, via text)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare
  d  text := p_day::text;
  mv jsonb;
  g  text;
begin
  if p_uid is null or p_day is null then return; end if;
  select m.data into mv from public.office_docs m
   where m.collection = 'crew_moves' and m.doc_id = d || '__' || p_uid::text;
  if found then
    -- moved for the day: that job only (nothing if he's off, or the job's gone)
    if coalesce(mv->>'off','') in ('true','1') or coalesce(mv->>'pid','') = '' then return; end if;
    return query
      select pr.doc_id, coalesce(nullif(pr.data->>'name',''),'Job'), pr.data->>'site', 'moved'::text
        from public.office_docs pr
       where pr.collection = 'projects' and pr.doc_id = mv->>'pid'
         and coalesce(pr.data->>'binned','') in ('','false','0');
    return;
  end if;
  g := public.crew_gang_of(p_uid);
  return query
    select pr.doc_id, coalesce(nullif(pr.data->>'name',''),'Job'), pr.data->>'site',
           case when jsonb_typeof(pr.data->'crew') = 'array' and jsonb_array_length(pr.data->'crew') > 0
                then 'crew' else 'gang' end
      from public.office_docs pr
     where pr.collection = 'projects'
       and coalesce(pr.data->>'binned','') in ('','false','0')
       and coalesce(pr.data->>'status','') <> 'Complete'   -- same jobs the schedule shows
       and public.crew_job_on_day(pr.data, d)
       and case when jsonb_typeof(pr.data->'crew') = 'array' and jsonb_array_length(pr.data->'crew') > 0
                then pr.data->'crew' ? p_uid::text
                else g <> '' and coalesce(pr.data->>'gang','') = g end
     order by 2;
end $$;
revoke all on function public.crew_jobs_on(uuid, date) from public, anon, authenticated;

-- Approved all-day holiday for this lad on p_day?
create or replace function public.crew_off_all_day(p_uid uuid, p_name text, p_day text)
returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.office_docs h
     where h.collection = 'holidays'
       and h.data->>'status' = 'approved'
       and coalesce(trim(h.data->>'time'),'') = ''
       and (h.data->>'uid' = p_uid::text or lower(trim(h.data->>'name')) = lower(trim(p_name)))
       and h.data->>'from' <= p_day
       and (case when coalesce(h.data->>'to','') >= h.data->>'from' then h.data->>'to' else h.data->>'from' end) >= p_day)
$$;
revoke all on function public.crew_off_all_day(uuid, text, text) from public, anon, authenticated;

-- The SIGNED-IN lad's bookings, day by day, p_from..p_to (at most 14 days).
-- Used by "My week" and to pre-fill blank days on his hours. One row per
-- job / diary item, or one row with job = null when nothing's booked.
-- kind: 'job' (gang / picked), 'moved' (one-day move), 'diary', 'holiday',
-- 'off' (moved off for the day) or 'none'. job = the job's name exactly as
-- the office has it (the office matches hours to jobs by name or site).
-- Weekends follow the alert: only a one-day move shows. Only ever his own —
-- crew can't read projects or crew_moves.
create or replace function public.crew_my_days(p_from date, p_to date)
returns table(day date, job text, site text, gang text, note text, kind text)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare
  me    uuid := auth.uid();
  v_to  date := least(p_to, p_from + 13);
  nm    text;
  g     text;
  dd    date;
  d     text;
  mv    jsonb;
  we    boolean;
  k     int;
  c     int;
begin
  if me is null or p_from is null or p_to is null or public.is_director() then return; end if;
  select p.full_name into nm from public.profiles p where p.id = me;
  g := public.crew_gang_of(me);
  dd := p_from;
  while dd <= v_to loop
    d := dd::text;  k := 0;  we := extract(isodow from dd) > 5;
    if public.crew_off_all_day(me, nm, d) then
      return query select dd, null::text, null::text, null::text, 'On holiday'::text, 'holiday'::text;
    else
      mv := (select m.data from public.office_docs m
              where m.collection = 'crew_moves' and m.doc_id = d || '__' || me::text);
      return query
        select dd, j.name, j.site, nullif(pr.data->>'gang',''),
               case when j.via = 'moved' then 'Moved here for the day' end,
               case when j.via = 'moved' then 'moved' else 'job' end
          from public.crew_jobs_on(me, dd) j
          left join public.office_docs pr on pr.collection = 'projects' and pr.doc_id = j.pid
         where not we or j.via = 'moved';   -- weekends: only if put on a job
      get diagnostics c = row_count;  k := k + c;
      -- his gang's diary items (weekdays, not when he's been moved for the day)
      if mv is null and g <> '' and not we then
        return query
          select dd, coalesce(nullif(ev.data->>'title',''),'Diary'), ev.data->>'site', g,
                 'Diary' || coalesce(' · ' || nullif(trim(ev.data->>'time'),''), ''), 'diary'::text
            from public.office_docs ev
           where ev.collection = 'events'
             and ev.data->>'gang' = g
             and ev.data->>'from' <= d
             and (case when coalesce(ev.data->>'to','') >= ev.data->>'from' then ev.data->>'to' else ev.data->>'from' end) >= d
           order by ev.data->>'time';
        get diagnostics c = row_count;  k := k + c;
      end if;
      if k = 0 then
        return query select dd, null::text, null::text, null::text,
          case when mv is not null then 'Off for the day' end,
          case when mv is not null then 'off' else 'none' end;
      end if;
    end if;
    dd := dd + 1;
  end loop;
end $$;
revoke all on function public.crew_my_days(date, date) from public, anon;
grant execute on function public.crew_my_days(date, date) to authenticated;

-- "My week" in the lads' app: today + 6 days (UK date).
create or replace function public.crew_my_week()
returns table(day date, job text, site text, gang text, note text, kind text)
language sql stable security definer set search_path = public as $$
  select * from public.crew_my_days((now() at time zone 'Europe/London')::date,
                                    (now() at time zone 'Europe/London')::date + 6)
$$;
revoke all on function public.crew_my_week() from public, anon;
grant execute on function public.crew_my_week() to authenticated;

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

  -- 7:30pm: where each lad is working tomorrow — his gang's jobs, or the jobs
  -- he's picked for, or where the office has moved him for the day (see
  -- crew_jobs_on). Weekdays only, EXCEPT a one-day move onto a Saturday /
  -- Sunday job (someone was put on it on purpose) still alerts.
  for r in
    with lads as (
      select p.id, p.full_name, public.crew_gang_of(p.id) as gang,
             exists (select 1 from public.office_docs m
                      where m.collection = 'crew_moves' and m.doc_id = t || '__' || p.id::text) as moved
        from public.profiles p
       where false   -- switched off (Dec 2026): nobody gets the 7:30pm where-tomorrow alert
    ),
    work as (
      -- jobs on the schedule (main dates + return visits), or his move
      select l.id, j.name as what, j.site, '' as tm
        from lads l
        cross join lateral public.crew_jobs_on(l.id, v_tom) j
       where extract(isodow from v_tom) <= 5 or l.moved
      union all
      -- diary items given to his gang (weekdays, not when he's moved)
      select l.id, coalesce(nullif(ev.data->>'title',''),'Diary'), ev.data->>'site',
             coalesce(ev.data->>'time','')
        from lads l
        join public.office_docs ev
          on ev.collection = 'events' and l.gang <> '' and ev.data->>'gang' = l.gang
       where extract(isodow from v_tom) <= 5 and not l.moved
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
      join work w on w.id = l.id
     -- not if he's booked off all day tomorrow
     where not public.crew_off_all_day(l.id, l.full_name, t)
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
