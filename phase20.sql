-- Phase 20 — NFC / iPhone Shortcuts background logging.
-- An iOS Shortcut (triggered by tapping an NFC tag) calls `shortcut_log` over the REST
-- API to log a habit without opening the app. The Shortcut can't hold a login session
-- (those expire hourly), so each user gets a long random "shortcut key" instead. The key
-- can ONLY log entries for its owner's habits — it can't read or delete anything — and
-- can be reset from Settings if it ever leaks.
-- Run once in the Supabase SQL Editor (Dashboard → SQL Editor → New query → paste → Run).
-- Idempotent / safe to re-run.

create table if not exists public.shortcut_keys (
  user_id     uuid primary key references auth.users(id) on delete cascade,
  secret      text not null unique,
  created_at  timestamptz not null default now()
);

-- Owner can read their own key; writes only go through get_shortcut_key() below.
alter table public.shortcut_keys enable row level security;

drop policy if exists "shortcut key readable by owner" on public.shortcut_keys;
create policy "shortcut key readable by owner" on public.shortcut_keys
  for select
  using (auth.uid() = user_id);

grant select on public.shortcut_keys to authenticated;

-- Returns the signed-in user's key, creating it on first use. reset => true issues a
-- new key (the old one stops working immediately).
create or replace function public.get_shortcut_key(reset boolean default false)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user   uuid := auth.uid();
  v_secret text;
begin
  if v_user is null then
    raise exception 'Not signed in';
  end if;
  -- Two v4 UUIDs = ~244 random bits.
  v_secret := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
  if reset then
    insert into shortcut_keys (user_id, secret) values (v_user, v_secret)
      on conflict (user_id) do update set secret = excluded.secret, created_at = now();
  else
    insert into shortcut_keys (user_id, secret) values (v_user, v_secret)
      on conflict (user_id) do nothing;
  end if;
  select secret into v_secret from shortcut_keys where user_id = v_user;
  return v_secret;
end;
$$;

revoke all on function public.get_shortcut_key(boolean) from public, anon;
grant execute on function public.get_shortcut_key(boolean) to authenticated;

-- Log a habit from a Shortcut. `code` is what the app's "Copy shortcut code" button
-- gives you: "<habit id>" or "<habit id>|<tag>". Returns {ok, message}; the message is
-- shown as the iPhone notification banner.
--   * A repeat of the same habit + tag within 2 minutes is skipped (accidental double tap).
--   * If the log completes the habit's active goal, the goal is stamped complete here
--     (the app's own celebration only fires for logs made inside the app).
create or replace function public.shortcut_log(key text, code text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user   uuid;
  v_habit  uuid;
  v_tag    text;
  v_code   text := trim(coalesce(code, ''));
  v_label  text;
  v_done   integer;
  h        record;
  g        record;
begin
  select user_id into v_user from shortcut_keys where secret = trim(coalesce(key, ''));
  if v_user is null then
    return json_build_object('ok', false, 'message',
      '❌ Shortcut key not recognized. Copy it again from the app''s Settings.');
  end if;

  begin
    v_habit := split_part(v_code, '|', 1)::uuid;
  exception when invalid_text_representation then
    return json_build_object('ok', false, 'message',
      '❌ That shortcut code is invalid. Copy it again from the habit''s screen.');
  end;
  if position('|' in v_code) > 0 then
    v_tag := nullif(trim(substring(v_code from position('|' in v_code) + 1)), '');
  end if;

  select id, name, emoji, tags into h from habits where id = v_habit and user_id = v_user;
  if not found then
    return json_build_object('ok', false, 'message',
      '❌ Habit not found — it may have been deleted. Nothing was logged.');
  end if;

  -- Match the tag to the habit's defined tags (case-insensitive) so it's stored with the
  -- exact spelling the app uses; refuse unknown tags rather than create stray ones.
  if v_tag is not null then
    select t into v_tag from unnest(h.tags) as t where lower(t) = lower(v_tag) limit 1;
    if v_tag is null then
      return json_build_object('ok', false, 'message',
        '❌ ' || h.emoji || ' ' || h.name || ' has no tag "'
        || trim(substring(v_code from position('|' in v_code) + 1))
        || '" anymore. Nothing was logged.');
    end if;
  end if;

  v_label := h.emoji || ' ' || h.name || coalesce(' · ' || v_tag, '');

  if exists (
    select 1 from entries
    where habit_id = v_habit
      and coalesce(tag, '') = coalesce(v_tag, '')
      and created_at > now() - interval '2 minutes'
  ) then
    return json_build_object('ok', true, 'message',
      '⏭️ Already logged ' || v_label || ' just now — skipped.');
  end if;

  insert into entries (user_id, habit_id, logged_at, tag) values (v_user, v_habit, now(), v_tag);

  -- Goal progress (same rule as goalProgress() in app.js: logs carrying the goal's tag
  -- since the goal was created).
  select * into g from goals
    where habit_id = v_habit and completed_at is null
    order by created_at desc limit 1;
  if found and g.tag = coalesce(v_tag, '') then
    select count(*) into v_done from entries
      where habit_id = v_habit and coalesce(tag, '') = g.tag and logged_at >= g.created_at;
    if v_done >= g.target_count then
      update goals set completed_at = now() where id = g.id;
      return json_build_object('ok', true, 'message',
        '🎉 Logged ' || v_label || ' — goal reached (' || g.target_count || '×)!'
        || coalesce(' 🎁 ' || g.reward, ''));
    end if;
    return json_build_object('ok', true, 'message',
      'Logged ' || v_label || ' · 🎯 ' || v_done || '/' || g.target_count);
  end if;

  return json_build_object('ok', true, 'message', 'Logged ' || v_label);
end;
$$;

revoke all on function public.shortcut_log(text, text) from public;
grant execute on function public.shortcut_log(text, text) to anon, authenticated;
