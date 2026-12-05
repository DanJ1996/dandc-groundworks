-- ==================================================================
-- CREW SECURITY — run once in Supabase (SQL editor). Safe to re-run.
--
-- 1) Day works sheets: the lads' app only ever gets PRICE-FREE copies.
--    Before this, rates/costs/markup and the sheet total were hidden on
--    screen but still sent to their phones. Now crew read and save
--    sheets through the functions below, which strip prices on the way
--    out and put the office's prices back on the way in. Directors are
--    unchanged (full access to the table).
--
-- 2) Holidays: a crew member can only send a request as "pending" —
--    they can't approve their own.
--
-- The app works before AND after this is run (it falls back to the old
-- way until these functions exist).
-- ==================================================================

-- ---------- 1) sheets ----------

-- remove every money figure from a sheet's data
create or replace function public.dw_strip_money(d jsonb)
returns jsonb language plpgsql immutable set search_path = public as $$
declare
  t text; k text; arr jsonb; out_arr jsonb; r jsonb;
begin
  d := coalesce(d, '{}'::jsonb);
  if d ? 'fields' then d := jsonb_set(d, '{fields,f_markup}', '""'::jsonb, true); end if;
  foreach t in array array['labour','plant','mat'] loop
    k := case when t = 'mat' then 'cost' else 'rate' end;
    arr := d #> array['lines', t];
    if arr is not null and jsonb_typeof(arr) = 'array' then
      out_arr := '[]'::jsonb;
      for r in select * from jsonb_array_elements(arr) loop
        out_arr := out_arr || jsonb_build_array(r - k);
      end loop;
      d := jsonb_set(d, array['lines', t], out_arr, true);
    end if;
  end loop;
  return d;
end $$;

-- put the office's prices back onto a crew-edited sheet, matching rows by
-- labour name / plant or material description (not by position)
create or replace function public.dw_merge_money(new_d jsonb, old_d jsonb)
returns jsonb language plpgsql immutable set search_path = public as $$
declare
  t text; k text; nkey text; arr jsonb; olds jsonb; out_arr jsonb; r jsonb; o jsonb;
  i int; used int[];
begin
  new_d := coalesce(new_d, '{}'::jsonb); old_d := coalesce(old_d, '{}'::jsonb);
  if (old_d #>> '{fields,f_markup}') is not null and (old_d #>> '{fields,f_markup}') <> '' then
    new_d := jsonb_set(new_d, '{fields,f_markup}', old_d #> '{fields,f_markup}', true);
  end if;
  foreach t in array array['labour','plant','mat'] loop
    k := case when t = 'mat' then 'cost' else 'rate' end;
    nkey := case when t = 'labour' then 'name' else 'desc' end;
    arr := new_d #> array['lines', t];
    olds := coalesce(old_d #> array['lines', t], '[]'::jsonb);
    if arr is null or jsonb_typeof(arr) <> 'array' then continue; end if;
    out_arr := '[]'::jsonb; used := array[]::int[];
    for r in select * from jsonb_array_elements(arr) loop
      r := r - k;
      for i in 0 .. jsonb_array_length(olds) - 1 loop
        o := olds -> i;
        if not (i = any(used))
           and lower(trim(coalesce(o ->> nkey, ''))) = lower(trim(coalesce(r ->> nkey, '')))
           and coalesce(o ->> k, '') <> '' then
          r := r || jsonb_build_object(k, o -> k);
          used := used || i;
          exit;
        end if;
      end loop;
      out_arr := out_arr || jsonb_build_array(r);
    end loop;
    new_d := jsonb_set(new_d, array['lines', t], out_arr, true);
  end loop;
  return new_d;
end $$;

-- list of sheets for the lads (no totals)
create or replace function public.crew_sheet_list()
returns table(id uuid, project text, client text, sheet_no text, work_date date, day text, creator_name text, mode text)
language sql security definer stable set search_path = public as $$
  select s.id, s.project, s.client, s.sheet_no, s.work_date, s.day, s.creator_name, s.data->>'mode'
  from public.sheets s
  where auth.uid() is not null
  order by s.work_date desc nulls last;
$$;

-- one sheet, prices removed
create or replace function public.crew_sheet(p_id uuid)
returns jsonb language sql security definer stable set search_path = public as $$
  select public.dw_strip_money(s.data) from public.sheets s
  where s.id = p_id and auth.uid() is not null;
$$;

-- save (new or existing) — office prices and the total are never changed by a crew save
create or replace function public.crew_sheet_save(p_id uuid, p_rec jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_id uuid; v_old jsonb; v_name text;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  select full_name into v_name from public.profiles where id = auth.uid();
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

revoke all on function public.crew_sheet_list() from public;
revoke all on function public.crew_sheet(uuid) from public;
revoke all on function public.crew_sheet_save(uuid, jsonb) from public;
grant execute on function public.crew_sheet_list() to authenticated;
grant execute on function public.crew_sheet(uuid) to authenticated;
grant execute on function public.crew_sheet_save(uuid, jsonb) to authenticated;

-- the table itself is now directors only (crew go through the functions above)
drop policy if exists sheets_select on public.sheets;
create policy sheets_select on public.sheets for select
  using (public.is_director());

drop policy if exists sheets_insert on public.sheets;
create policy sheets_insert on public.sheets for insert
  with check (public.is_director());

drop policy if exists sheets_update on public.sheets;
create policy sheets_update on public.sheets for update
  using (public.is_director())
  with check (public.is_director());

-- ---------- 2) holidays: crew can't approve their own ----------
drop policy if exists office_docs_hol_pending on public.office_docs;
create policy office_docs_hol_pending on public.office_docs
  as restrictive for all to authenticated
  using (true)
  with check (
    collection <> 'holidays'
    or public.is_director()
    or coalesce(data->>'status', 'pending') = 'pending'
  );
