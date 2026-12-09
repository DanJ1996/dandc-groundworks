-- ==================================================================
-- D&C Site Office — FASTER DAY WORKS SHEETS (pre-fills, photos, numbers)
--
-- HOW TO RUN: open Supabase → SQL Editor → New query, paste this WHOLE
-- file in, press Run. Safe to run again any time.
-- Run it AFTER the older files (dayworks-schema.sql, office-schema.sql,
-- crew-security.sql, office-push.sql, office-crew-alerts.sql,
-- office-crew-notices.sql, office-hire-checks.sql).
-- The app keeps working before this is run — the new sheet just can't
-- pre-fill as much, and nobody is on the trial yet.
--
-- What it adds:
--   1) The trial switch: directors pick who gets the new day works sheet
--      (Team tab). Each lad's app asks crew_dw_trial() "am I on it?" —
--      he never reads the setting itself.
--   2) Lads' names for the sheet's Labour list (names + trade only).
--   3) Who was booked on a job that day, with the hours they put in for
--      that job (names + hours only — never rates).
--   4) Plant that's likely on site that day (hire bookings to that site)
--      and material units from the rate book (no prices). The sheet's
--      Role / Plant / Materials pick-lists show the rate book's own wording
--      (crew_rate_lines: category, description, unit — never the rate), so
--      lines the lads send price themselves in the office.
--   5) Sheet photos go into the private office-files bucket, under
--      dayworks/<lad's id>/… — lads upload their own, everyone signed in
--      can view sheet photos (sheets are shared with the crew already).
--   6) Automatic sheet numbers per job (DW-001, DW-002… / VAR-001…) for
--      sheets made on the new sheet, never a duplicate on the same job.
--   7) Sending the same sheet twice (lost signal mid-send) updates the one
--      sheet instead of making a copy. Directors still get the phone alert
--      (now says if the client wasn't on site to sign, and how many photos).
-- ==================================================================

-- small helper: the signed-in person's role ('' if not signed in)
create or replace function public.dw_my_role()
returns text language sql stable security definer set search_path = public as $$
  select coalesce((select role from public.profiles where id = auth.uid()), '')
$$;
revoke all on function public.dw_my_role() from public, anon, authenticated;

-- ---------- 1) trial switch ----------
-- Setting lives in office_docs ('settings','dw_trial'): {uids:[...], until:'YYYY-MM-DD'}.
-- Directors read/write it directly. Before a director saves it, the lead
-- hand(s) (role lead_crew) are on the trial.
create or replace function public.crew_dw_trial()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  s jsonb; me uuid := auth.uid(); r text;
begin
  if me is null then return jsonb_build_object('on', false); end if;
  r := public.dw_my_role();
  select data into s from public.office_docs where collection = 'settings' and doc_id = 'dw_trial';
  if s is null then
    return jsonb_build_object('on', r = 'lead_crew', 'until', null, 'default', true);
  end if;
  return jsonb_build_object(
    'on', coalesce(s->>'all','') = 'true'
          or (jsonb_typeof(s->'uids') = 'array' and s->'uids' ? me::text),
    'until', s->>'until');
end $$;
revoke all on function public.crew_dw_trial() from public, anon;
grant execute on function public.crew_dw_trial() to authenticated;

-- ---------- 2) names for the Labour list ----------
-- Active people on the Team tab (+ any login that isn't a director),
-- name and trade only. No rates, no gangs, no cards.
create or replace function public.crew_dw_team()
returns table(name text, trade text)
language sql stable security definer set search_path = public as $$
  with t as (
    select trim(e.data->>'name') as name, nullif(trim(e.data->>'role'),'') as trade
      from public.office_docs e
     where e.collection = 'employees'
       and coalesce(e.data->>'active','') <> 'false'
       and coalesce(trim(e.data->>'name'),'') <> ''
    union all
    select trim(p.full_name), null
      from public.profiles p
     where coalesce(p.role,'') <> 'director' and coalesce(trim(p.full_name),'') <> ''
  )
  select (array_agg(name order by trade nulls last))[1], max(trade)
    from t
   where public.dw_my_role() <> ''
   group by lower(name)
   order by 1
$$;
revoke all on function public.crew_dw_team() from public, anon;
grant execute on function public.crew_dw_team() to authenticated;

-- projects that a day works job name / project id / site points at
create or replace function public.dw_job_projects(p_job text)
returns table(pid text, name text, site text, gang text, crew jsonb)
language sql stable security definer set search_path = public as $$
  select pr.doc_id, pr.data->>'name', pr.data->>'site', nullif(pr.data->>'gang',''),
         case when jsonb_typeof(pr.data->'crew') = 'array' then pr.data->'crew' else '[]'::jsonb end
    from public.office_docs pr
   where pr.collection = 'projects'
     and coalesce(pr.data->>'binned','') in ('','false','0')
     and coalesce(trim(p_job),'') <> ''
     and (pr.doc_id = p_job
          or lower(trim(pr.data->>'name'))  = lower(trim(p_job))
          or lower(trim(pr.data->>'dwJob')) = lower(trim(p_job))
          or lower(trim(pr.data->>'site'))  = lower(trim(p_job)))
$$;
revoke all on function public.dw_job_projects(text) from public, anon, authenticated;

-- ---------- 3) who was on this job that day + their hours ----------
-- Booked = one-day move to the job > picked on the job > the job's gang
-- (same rules as "My week"). Plus anyone who put hours against this job
-- for that day. hours = what they entered on their own hours for the job
-- that day (null if nothing yet). Names + hours only.
create or replace function public.crew_job_lads(p_pid text, p_day date)
returns table(name text, trade text, hours numeric, booked boolean)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare
  wk  text;
  dow int;
  pids text[];
  keys text[];
begin
  if public.dw_my_role() = '' or p_day is null or coalesce(trim(p_pid),'') = '' then return; end if;
  wk  := (p_day - (extract(isodow from p_day)::int - 1))::text;
  dow := extract(isodow from p_day)::int - 1;
  select array_agg(j.pid),
         array_agg(distinct k) filter (where k is not null and k <> '')
    into pids, keys
    from public.dw_job_projects(p_pid) j
    left join lateral unnest(array[lower(trim(j.name)), lower(trim(j.site))]) k on true;
  keys := coalesce(keys, array[]::text[]) || lower(trim(p_pid));
  pids := coalesce(pids, array[]::text[]);
  return query
  with booked as (
    -- logins: their bookings that day (moves / picked / gang)
    select trim(p.full_name) as nm
      from public.profiles p
     where coalesce(trim(p.full_name),'') <> ''
       and cardinality(pids) > 0
       and exists (select 1 from public.crew_jobs_on(p.id, p_day) j where j.pid = any(pids))
    union
    -- Team-tab lads without a login, on the job's gang (when nobody's picked)
    select trim(e.data->>'name')
      from public.office_docs e
      join public.dw_job_projects(p_pid) j on j.gang is not null and jsonb_array_length(j.crew) = 0
       and public.crew_job_on_day((select data from public.office_docs where collection='projects' and doc_id=j.pid), p_day::text)
     where e.collection = 'employees'
       and coalesce(e.data->>'active','') <> 'false'
       and coalesce(e.data->>'gang','') = j.gang
       and coalesce(trim(e.data->>'name'),'') <> ''
       and not exists (select 1 from public.profiles p where lower(trim(p.full_name)) = lower(trim(e.data->>'name')))
  ),
  hrs as (
    select coalesce(nullif(trim(h.data->>'name'),''), trim(p.full_name)) as nm,
           sum(coalesce(nullif(x->>'h','')::numeric,0)) as h
      from public.office_docs h
      left join public.profiles p on p.id::text = split_part(h.doc_id,'__',1)
      cross join lateral jsonb_array_elements(case when jsonb_typeof(h.data->'entries') = 'array' then h.data->'entries' else '[]'::jsonb end) x
     where h.collection = 'crew_hours'
       and h.data->>'week' = wk
       and (x->>'d') = dow::text
       and lower(trim(x->>'loc')) = any(keys)
     group by 1
    having sum(coalesce(nullif(x->>'h','')::numeric,0)) > 0
  ),
  everyone as (
    select nm from booked union select nm from hrs where nm is not null
  )
  select ev.nm,
         (select nullif(trim(e.data->>'role'),'') from public.office_docs e
           where e.collection = 'employees' and lower(trim(e.data->>'name')) = lower(ev.nm) limit 1),
         (select h.h from hrs h where lower(h.nm) = lower(ev.nm) limit 1),
         exists (select 1 from booked b where lower(b.nm) = lower(ev.nm))
    from (select distinct on (lower(nm)) nm from everyone order by lower(nm)) ev
   order by 1;
end $$;
revoke all on function public.crew_job_lads(text, date) from public, anon;
grant execute on function public.crew_job_lads(text, date) to authenticated;

-- ---------- 4) plant likely on site + material units ----------
-- Machines on hire bookings going to this job's site on that day. Names only.
create or replace function public.crew_job_plant(p_pid text, p_day date)
returns table(name text)
language sql stable security definer set search_path = public as $$
  select distinct coalesce(nullif(i.data->>'name',''), nullif(l->>'itemName',''))
    from public.office_docs b
    cross join lateral jsonb_array_elements(
           case when jsonb_typeof(b.data->'lines') = 'array' and jsonb_array_length(b.data->'lines') > 0
                then b.data->'lines'
                else jsonb_build_array(jsonb_build_object('item', b.data->>'item', 'itemName', b.data->>'itemName')) end) l
    left join public.office_docs i on i.collection = 'hire_items' and i.doc_id = l->>'item'
   where public.dw_my_role() <> ''
     and b.collection = 'hire_bookings'
     and coalesce(b.data->>'status','') <> 'returned'
     and coalesce(b.data->>'from','') <= p_day::text
     and (coalesce(b.data->>'rolling','') = 'true'
          or coalesce(nullif(b.data->>'collectDate',''), nullif(b.data->>'to',''), b.data->>'from') >= p_day::text)
     and exists (select 1 from public.dw_job_projects(p_pid) j
                  where coalesce(trim(j.site),'') <> ''
                    and lower(trim(b.data->>'site')) = lower(trim(j.site)))
     and coalesce(nullif(i.data->>'name',''), nullif(l->>'itemName','')) is not null
$$;
revoke all on function public.crew_job_plant(text, date) from public, anon;
grant execute on function public.crew_job_plant(text, date) to authenticated;

-- Material name + unit from the rate book. Never the price.
create or replace function public.crew_dw_units()
returns table(name text, unit text)
language sql stable security definer set search_path = public as $$
  select distinct on (lower(trim(data->>'desc'))) trim(data->>'desc'), nullif(trim(data->>'unit'),'')
    from public.office_docs
   where collection = 'rates'
     and public.dw_my_role() <> ''
     and coalesce(trim(data->>'desc'),'') <> ''
     and coalesce(trim(data->>'unit'),'') <> ''
   order by lower(trim(data->>'desc'))
$$;
revoke all on function public.crew_dw_units() from public, anon;
grant execute on function public.crew_dw_units() to authenticated;

-- The whole rate book for the sheet's pick-lists: category, description and unit.
-- NEVER the rate — crew pick the office's exact wording so the office can price it.
create or replace function public.crew_rate_lines()
returns table(cat text, name text, unit text)
language sql stable security definer set search_path = public as $$
  select distinct on (lower(coalesce(trim(data->>'cat'),'')), lower(trim(data->>'desc')))
         coalesce(trim(data->>'cat'),''), trim(data->>'desc'), coalesce(trim(data->>'unit'),'')
    from public.office_docs
   where collection = 'rates'
     and public.dw_my_role() <> ''
     and coalesce(trim(data->>'desc'),'') <> ''
   order by lower(coalesce(trim(data->>'cat'),'')), lower(trim(data->>'desc'))
$$;
revoke all on function public.crew_rate_lines() from public, anon;
grant execute on function public.crew_rate_lines() to authenticated;

-- ---------- 5) sheet photos in storage ----------
drop policy if exists dw_photos_crew_write on storage.objects;
create policy dw_photos_crew_write on storage.objects for insert to authenticated
  with check (bucket_id = 'office-files' and name like 'dayworks/' || auth.uid()::text || '/%');

drop policy if exists dw_photos_read on storage.objects;
create policy dw_photos_read on storage.objects for select to authenticated
  using (bucket_id = 'office-files' and name like 'dayworks/%');

-- ---------- 6) automatic sheet numbers ----------
-- Only for sheets that ask for one (data.autoNo = '1', set by the new sheet).
-- Blank or already used on this job → next free DW-### (VAR-### for variations).
create or replace function public.dw_sheet_number()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  pre text; n bigint; taken boolean;
begin
  if coalesce(new.data->>'autoNo','') <> '1' then return new; end if;
  pre := case when coalesce(new.data->>'mode','') = 'variation' then 'VAR-' else 'DW-' end;
  perform pg_advisory_xact_lock(hashtext('dw_no:' || lower(coalesce(trim(new.project),''))));
  taken := coalesce(trim(new.sheet_no),'') = '' or exists (
    select 1 from public.sheets s
     where s.id <> new.id
       and lower(coalesce(trim(s.project),'')) = lower(coalesce(trim(new.project),''))
       and lower(trim(s.sheet_no)) = lower(trim(new.sheet_no)));
  -- an edit or re-send of a sheet that already has its number keeps it
  if taken and tg_op = 'UPDATE' and coalesce(trim(old.sheet_no),'') <> ''
     and lower(coalesce(trim(old.project),'')) = lower(coalesce(trim(new.project),''))
     and not exists (select 1 from public.sheets s
                      where s.id <> new.id
                        and lower(coalesce(trim(s.project),'')) = lower(coalesce(trim(new.project),''))
                        and lower(trim(s.sheet_no)) = lower(trim(old.sheet_no))) then
    new.sheet_no := old.sheet_no;
    new.data := jsonb_set(coalesce(new.data,'{}'::jsonb), '{fields,f_sheet}', to_jsonb(new.sheet_no), true);
    return new;
  end if;
  if taken then
    select coalesce(max(nullif(regexp_replace(s.sheet_no, '^' || pre, '', 'i'),'')::bigint), 0) + 1 into n
      from public.sheets s
     where s.id <> new.id
       and lower(coalesce(trim(s.project),'')) = lower(coalesce(trim(new.project),''))
       and s.sheet_no ~* ('^' || pre || '[0-9]{1,9}$');
    new.sheet_no := pre || lpad(n::text, 3, '0');
    new.data := jsonb_set(coalesce(new.data,'{}'::jsonb), '{fields,f_sheet}', to_jsonb(new.sheet_no), true);
  end if;
  return new;
end $$;
revoke all on function public.dw_sheet_number() from public, anon, authenticated;

drop trigger if exists sheets_number on public.sheets;
create trigger sheets_number
  before insert or update of sheet_no, project on public.sheets
  for each row execute function public.dw_sheet_number();

-- ---------- 7) crew save: no copies when a send is retried ----------
-- Same as crew-security.sql's version, plus: a new sheet carrying a draftId
-- the same person already sent updates that sheet instead of adding another.
create or replace function public.crew_sheet_save(p_id uuid, p_rec jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_id uuid; v_old jsonb; v_name text; v_draft text := nullif(p_rec #>> '{data,draftId}','');
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  select full_name into v_name from public.profiles where id = auth.uid();
  if p_id is null and v_draft is not null then
    -- two sends of the same draft at once (queue + Send tap) wait for each other
    perform pg_advisory_xact_lock(hashtext('dwdraft:' || auth.uid()::text || ':' || v_draft));
    select id into p_id from public.sheets
     where created_by = auth.uid() and data->>'draftId' = v_draft
     order by created_at limit 1;
  end if;
  if p_id is null then
    insert into public.sheets(created_by, creator_name, project, client, sheet_no, work_date, day, data)
    values (auth.uid(), coalesce(v_name, p_rec->>'creator_name'),
            nullif(p_rec->>'project',''), nullif(p_rec->>'client',''), nullif(p_rec->>'sheet_no',''),
            nullif(p_rec->>'work_date','')::date, nullif(p_rec->>'day',''),
            public.dw_strip_money(coalesce(p_rec->'data','{}'::jsonb)))
    returning id into v_id;
    return v_id;
  end if;
  select data into v_old from public.sheets where id = p_id;
  if not found then raise exception 'sheet not found'; end if;
  update public.sheets set
    project   = nullif(p_rec->>'project',''),
    client    = nullif(p_rec->>'client',''),
    sheet_no  = nullif(p_rec->>'sheet_no',''),
    work_date = nullif(p_rec->>'work_date','')::date,
    day       = nullif(p_rec->>'day',''),
    data      = public.dw_merge_money(coalesce(p_rec->'data','{}'::jsonb), v_old),
    updated_at = now()
  where id = p_id;
  return p_id;
end $$;
revoke all on function public.crew_sheet_save(uuid, jsonb) from public;
grant execute on function public.crew_sheet_save(uuid, jsonb) to authenticated;

-- ---------- 8) the directors' phone alert (same trigger, a bit more info) ----------
create or replace function public.push_on_sheet()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  r    text := coalesce((select role from public.profiles where id = new.created_by),'');
  nm   text := coalesce(nullif(new.creator_name,''),
                        (select full_name from public.profiles where id = new.created_by),
                        'A crew member');
  what text := case when coalesce(new.data->>'mode','') = 'variation'
                    then 'variation' else 'day works sheet' end;
  np   int  := case when jsonb_typeof(new.data->'attachments') = 'array'
                    then jsonb_array_length(new.data->'attachments') else 0 end;
  line text := coalesce(nullif(new.project,'')||E'\n','')
             ||coalesce('Sheet '||nullif(new.sheet_no,''),'')
             ||coalesce(' · '||public.push_sched_fmt(new.work_date::text),'')
             ||case when np > 0 then ' · '||np||' photo'||case when np > 1 then 's' else '' end else '' end
             ||case when coalesce(new.data #>> '{fields,f_nosig}','') = '1'
                    then E'\n⚠ Not signed — client not on site'
                         ||coalesce(' (instructed by '||nullif(trim(new.data #>> '{fields,f_by}'),'')||')','')
                    else '' end;
begin
  if r = 'director' then return new; end if;   -- only crew submissions ping
  perform public.push_send(
    nm||' submitted a '||what,
    nullif(line,''),
    'sheet-'||new.id::text, null, 'office.html#dayworks');
  return new;
exception when others then
  raise warning 'push_on_sheet failed: %', sqlerrm;
  return new;
end $$;

drop trigger if exists sheets_push on public.sheets;
create trigger sheets_push
  after insert on public.sheets
  for each row
  execute function public.push_on_sheet();

-- ---------- 9) directors on jobs too ----------
-- Daniel and Chris work on site, so a director's gang on the Team tab counts
-- for "who's on this job" (the evening crew alert still only goes to crew).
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
