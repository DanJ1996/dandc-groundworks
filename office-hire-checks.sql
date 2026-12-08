-- ==================================================================
-- D&C Site Office — HIRE DELIVERY & COLLECTION CHECKS
-- Paste this WHOLE file into Supabase → SQL Editor → New query → Run.
-- Safe to re-run. Needs office-schema.sql run first.
--
-- The driver picked on a hire booking (e.g. Dave) gets a "Deliveries"
-- tab on his app: address, kit, customer + phone, and a checklist
-- (delivered / collected, fuel, a photo of all 4 sides of each machine).
-- When he sends it, the booking flips to "on hire" / "returned", the
-- check + photos show on the booking in the directors' Hire tab, and
-- directors get a phone alert (if alerts are set up).
--
-- Crew never see prices: they only get the fields listed below, and
-- only for bookings where they are the driver.
-- ==================================================================

-- 1) What the driver sees — his own open bookings, no money.
create or replace function public.crew_hire_jobs()
returns setof jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id',       b.doc_id,
    'kind',     case when b.data->>'status' = 'out' then 'collection' else 'delivery' end,
    'date',     case when b.data->>'status' = 'out'
                     then coalesce(nullif(b.data->>'to',''), b.data->>'from')
                     else b.data->>'from' end,
    'customer', b.data->>'customer',
    'phone',    b.data->>'phone',
    'site',     b.data->>'site',
    'machines', (
      select coalesce(jsonb_agg(coalesce(nullif(i.data->>'name',''), nullif(l->>'itemName',''), 'Machine')), '[]'::jsonb)
      from jsonb_array_elements(
             case when jsonb_typeof(b.data->'lines') = 'array' and jsonb_array_length(b.data->'lines') > 0
                  then b.data->'lines'
                  else jsonb_build_array(jsonb_build_object('item', b.data->>'item', 'itemName', b.data->>'itemName')) end
           ) l
      left join public.office_docs i on i.collection = 'hire_items' and i.doc_id = l->>'item'
    )
  )
  from public.office_docs b
  where b.collection = 'hire_bookings'
    and auth.uid() is not null
    and b.data->>'driver' = auth.uid()::text
    and coalesce(b.data->>'status','') <> 'returned';
$$;
revoke all on function public.crew_hire_jobs() from public;
grant execute on function public.crew_hire_jobs() to authenticated;

-- 2) The driver sends a finished checklist. Saves it for the office,
--    moves the booking on, and pings the directors.
create or replace function public.crew_hire_check(p_id text, p_kind text, p_data jsonb)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_b    jsonb;
  v_name text;
  v_kit  text;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  if p_kind not in ('delivery','collection') then raise exception 'unknown check'; end if;
  select data into v_b from public.office_docs where collection = 'hire_bookings' and doc_id = p_id;
  if not found then raise exception 'booking not found'; end if;
  if coalesce(v_b->>'driver','') <> auth.uid()::text then raise exception 'not your booking'; end if;
  select full_name into v_name from public.profiles where id = auth.uid();

  insert into public.office_docs(collection, doc_id, data, updated_at)
  values ('hire_checks', p_id || '__' || p_kind,
          coalesce(p_data,'{}'::jsonb) || jsonb_build_object(
            'booking', p_id, 'kind', p_kind, 'by', coalesce(v_name,''),
            'uid', auth.uid(), 'at', now()),
          now())
  on conflict (collection, doc_id) do update set data = excluded.data, updated_at = now();

  update public.office_docs
     set data = data || case when p_kind = 'delivery'
                             then jsonb_build_object('status','out','deliveredAt', now())
                             else jsonb_build_object('status','returned','collectedAt', now(),
                                    'offHire', to_char(now() at time zone 'Europe/London','YYYY-MM-DD')) end,
         updated_at = now()
   where collection = 'hire_bookings' and doc_id = p_id;

  -- phone alert to the directors (only if office-push.sql / office-crew-alerts.sql are set up)
  if to_regprocedure('public.push_send(text,text,text,uuid,text)') is not null then
    select string_agg(coalesce(nullif(i.data->>'name',''), l->>'itemName'), ', ') into v_kit
      from jsonb_array_elements(coalesce(v_b->'lines','[]'::jsonb)) l
      left join public.office_docs i on i.collection = 'hire_items' and i.doc_id = l->>'item';
    perform public.push_send(
      case when p_kind = 'delivery' then 'Plant delivered' else 'Plant collected' end,
      coalesce(nullif(v_kit,''),'Hire') || ' · ' || coalesce(v_b->>'customer','') || ' · by ' || coalesce(v_name,'crew'),
      'hire-' || p_id || '-' || p_kind, null, 'office.html#hire');
  end if;
end $$;
revoke all on function public.crew_hire_check(text, text, jsonb) from public;
grant execute on function public.crew_hire_check(text, text, jsonb) to authenticated;

-- 3) Photos: a lad can upload into (and view) ONLY his own folder
--    hire-checks/<his id>/… in the private office-files bucket.
--    Directors already see every file in the bucket.
drop policy if exists hire_photos_crew_write on storage.objects;
create policy hire_photos_crew_write on storage.objects for insert to authenticated
  with check (bucket_id = 'office-files' and name like 'hire-checks/' || auth.uid()::text || '/%');

drop policy if exists hire_photos_crew_read on storage.objects;
create policy hire_photos_crew_read on storage.objects for select to authenticated
  using (bucket_id = 'office-files' and name like 'hire-checks/' || auth.uid()::text || '/%');
