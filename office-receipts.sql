-- ==================================================================
-- D&C Site Office — RECEIPTS (photos of receipts → live job costs)
-- Paste this WHOLE file into Supabase → SQL Editor → New query → Run.
-- Safe to re-run.
--
-- Anyone signed in (directors, Dave, the lads) can photograph a receipt
-- in the app and say which job it's for. The receipt-read function reads
-- it (supplier, date, items, net / VAT / total, delivery address) and
-- matches the job from the address. Directors see everything in the
-- office; crew can only add receipts and see a list of what they sent —
-- never any amounts.
-- ==================================================================

create table if not exists public.receipts (
  id              uuid primary key default gen_random_uuid(),
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  created_by      uuid default auth.uid(),
  by_name         text,
  photo_path      text not null,          -- office-files bucket: receipts/<uid>/<file>
  job_name        text,                   -- the job picked when it was sent
  project_id      text,                   -- the job it counts against (office_docs projects doc_id)
  job_src         text,                   -- picked / address / office
  addr_project_id text,                   -- job the address on the receipt matched (may differ from picked)
  note            text,                   -- "what's it for"
  status          text not null default 'new',   -- new / read / failed
  read_error      text,
  supplier        text,
  doc_date        date,
  doc_no          text,
  net             numeric,
  vat             numeric,
  total           numeric,
  address         text,
  postcode        text,
  items           jsonb,
  dext_at         timestamptz,            -- when it was sent to Dext from the office
  checked         boolean not null default false,
  dup_ok          boolean not null default false   -- director said: not a duplicate, a separate purchase
);
alter table public.receipts add column if not exists dup_ok boolean not null default false;
create index if not exists receipts_created on public.receipts (created_at desc);
create index if not exists receipts_project on public.receipts (project_id);
alter table public.receipts enable row level security;

revoke all on public.receipts from anon;
grant select, update, delete on public.receipts to authenticated;
-- Insert: only the columns the app sends. Status, amounts, checked, Dext date etc can't be set by whoever adds it.
revoke insert on public.receipts from authenticated;
grant insert (id, photo_path, by_name, job_name, project_id, job_src, note) on public.receipts to authenticated;

-- Directors: everything.
drop policy if exists receipts_dir on public.receipts;
create policy receipts_dir on public.receipts for all to authenticated
  using (public.is_director()) with check (public.is_director());

-- Crew: may add their own receipts (no reading back — amounts stay with the directors).
drop policy if exists receipts_crew_add on public.receipts;
create policy receipts_crew_add on public.receipts for insert to authenticated
  with check (created_by = auth.uid()
              and photo_path ~ ('^receipts/' || auth.uid()::text || '/[A-Za-z0-9_-]+\.(jpg|jpeg|png|webp|pdf)$'));

-- Crew receipts carry their own name (can't post as someone else).
create or replace function public.receipts_stamp()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.created_by := auth.uid();
  if not public.is_director() then
    new.by_name := (select p.full_name from public.profiles p where p.id = auth.uid());
    new.project_id := null;  -- crew pick by job name; the reader turns it into the job
  end if;
  return new;
end $$;
drop trigger if exists receipts_stamp on public.receipts;
create trigger receipts_stamp before insert on public.receipts
  for each row execute function public.receipts_stamp();

-- Crew: the list of what they sent, without money.
create or replace function public.crew_my_receipts()
returns table (id uuid, created_at timestamptz, job_name text, note text, status text)
language sql stable security definer set search_path = public as $$
  select r.id, r.created_at, r.job_name, r.note, r.status
    from public.receipts r
   where r.created_by = auth.uid()
     and r.created_at > now() - interval '21 days'
   order by r.created_at desc
   limit 60
$$;
revoke all on function public.crew_my_receipts() from public, anon;
grant execute on function public.crew_my_receipts() to authenticated;

-- Photos: anyone signed in can upload into their own receipts folder; only directors can view them.
drop policy if exists receipts_photo_write on storage.objects;
create policy receipts_photo_write on storage.objects for insert to authenticated
  with check (bucket_id = 'office-files'
              and name ~ ('^receipts/' || auth.uid()::text || '/[A-Za-z0-9_-]+\.(jpg|jpeg|png|webp|pdf)$'));

drop policy if exists receipts_photo_read on storage.objects;
create policy receipts_photo_read on storage.objects for select to authenticated
  using (bucket_id = 'office-files' and name like 'receipts/%' and public.is_director());

drop policy if exists receipts_photo_remove on storage.objects;
create policy receipts_photo_remove on storage.objects for delete to authenticated
  using (bucket_id = 'office-files' and name like 'receipts/%' and public.is_director());

notify pgrst, 'reload schema';
