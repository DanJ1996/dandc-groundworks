-- ==================================================================
-- D&C Site Office — "ALL HOURS ARE IN" phone alert for the office
-- Paste this WHOLE file into Supabase → SQL Editor → New query → Run.
-- Safe to re-run. Needs office-push.sql run first (it reuses push_send
-- and the same edge function / secrets — nothing else to set up).
--
-- What it does: when the LAST lad taps "Submit my hours" for a week —
-- i.e. every non-director on the team now has their hours in — it pings
-- every director's phone once: "All hours are in for w/c …".
-- Fires whenever the week completes (usually a Friday), not on a timer.
--
-- Note: "everyone" = every profile whose role is NOT 'director'. Keep the
-- logins tidy — an old crew member's leftover login would stop it firing,
-- because the week would never look complete.
-- ==================================================================

create or replace function public.push_on_hours()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_week      text := new.data->>'week';
  v_expected  int;
  v_submitted int;
begin
  -- Only when this save is a fresh "Submit" (the submittedAt stamp just changed).
  if coalesce(new.data->>'submittedAt','') = '' then return new; end if;
  if tg_op = 'UPDATE' and coalesce(new.data->>'submittedAt','') = coalesce(old.data->>'submittedAt','') then
    return new;
  end if;
  if coalesce(v_week,'') = '' then return new; end if;

  -- Everyone who's expected to put hours in = the crew (non-directors).
  select count(*) into v_expected from public.profiles where role is distinct from 'director';
  if coalesce(v_expected,0) = 0 then return new; end if;

  -- How many of them have submitted for this week (this save included).
  select count(*) into v_submitted
    from public.office_docs
    where collection = 'crew_hours'
      and data->>'week' = v_week
      and coalesce(data->>'submittedAt','') <> '';

  if v_submitted >= v_expected then
    perform public.push_send(
      'All hours are in',
      'Every lad has submitted their hours for w/c '||public.push_sched_fmt(v_week)||'.',
      'hours-'||v_week);   -- same tag = one notification per week, not a pile-up
  end if;
  return new;
exception when others then
  raise warning 'push_on_hours failed: %', sqlerrm;
  return new;
end $$;

drop trigger if exists office_docs_hours_push on public.office_docs;
create trigger office_docs_hours_push
  after insert or update on public.office_docs
  for each row
  when (new.collection = 'crew_hours')
  execute function public.push_on_hours();
