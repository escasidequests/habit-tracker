-- Phase 19 — Moments: a standalone timeline of one-off dated events.
-- A "moment" isn't a habit (no repetition, no reminders, no trend) — it's a single
-- thing you want to remember the date of ("started wearing my Oura ring"). Own table
-- so the habit/reminder/goal logic never has to special-case a non-recurring thing.
-- Run once in the Supabase SQL Editor (Dashboard → SQL Editor → New query → paste → Run).

create table if not exists public.milestones (
  id           uuid primary key default gen_random_uuid(),
  user_id      uuid not null references auth.users(id) on delete cascade,
  title        text not null,
  emoji        text not null default '📍',
  happened_on  date not null,          -- the event day (backdatable); a day, not a timestamp
  note         text,
  category     text,                    -- free-text label for grouping (e.g. Health, Home)
  photo_path   text,                    -- reuses the habit-photos storage bucket
  created_at   timestamptz not null default now()
);

create index if not exists milestones_user_id_idx     on public.milestones(user_id);
create index if not exists milestones_happened_on_idx  on public.milestones(happened_on);

-- Row Level Security — same "private to owner" policy as habits/entries.
alter table public.milestones enable row level security;

drop policy if exists "milestones are private to owner" on public.milestones;
create policy "milestones are private to owner" on public.milestones
  for all
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

grant select, insert, update, delete on public.milestones to authenticated;
