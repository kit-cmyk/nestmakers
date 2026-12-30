-- Kindred — privacy and access hardening.
-- Run LAST, after every other SQL file. Safe to re-run, over any earlier state.
-- This is the only definition of public_profiles, get_browse_profiles,
-- get_thread_list and the medical-files bucket and policies.
-- One transaction: the checks at the end roll everything back if one fails.
begin;

do $$ begin
  if to_regclass('public.browse_passes') is null
     or to_regclass('public.profile_views') is null
     or to_regclass('public.blocked_users') is null then
    raise exception 'Run schema.sql and ranking.sql first';
  end if;
end $$;

-- ─── row level security on for every app table ───────────────────────────────
do $$ declare t text; begin
  foreach t in array array['profiles', 'likes', 'matches', 'threads', 'messages', 'reports',
                           'blocked_users', 'ratings', 'profile_views', 'browse_passes'] loop
    if to_regclass('public.' || t) is not null then
      execute format('alter table public.%I enable row level security', t);
    end if;
  end loop;
end $$;

-- ─── columns older installs may lack ─────────────────────────────────────────
alter table profiles
  add column if not exists prompts jsonb default '[]'::jsonb,
  add column if not exists profile_photo_urls text[] default '{}',
  add column if not exists latitude float8, add column if not exists longitude float8,
  add column if not exists break_until timestamptz,
  add column if not exists preference_visibility jsonb default '{}',
  add column if not exists notif_push_enabled boolean default true,
  add column if not exists notif_new_match boolean default true,
  add column if not exists notif_new_message boolean default true,
  add column if not exists notif_new_like boolean default true,
  add column if not exists notif_cool_down boolean default true,
  add column if not exists notif_journey_updates boolean default false,
  add column if not exists notif_email_enabled boolean default true,
  add column if not exists notif_email_weekly_digest boolean default false,
  add column if not exists notif_email_safety_alerts boolean default true;

-- ─── profiles: clients may only write these columns ──────────────────────────
-- RLS limits rows, not columns: without this a user can verify themselves.
-- A new client-written column must be added to the grant below.
drop policy if exists "profiles_select" on profiles;
create policy "profiles_select" on profiles for select using (id = auth.uid());
revoke insert, update on profiles from public, anon, authenticated;
grant insert (id, email) on profiles to authenticated;
grant update (first_name, last_name, display_name, is_anonymous, date_of_birth, country, role, giver_types,
  insemination_preference, involvement_level, bio, prompts, ethnicity, education, hair_color, eye_color, blood_type,
  alcohol_frequency, smoking_frequency, drug_frequency, profile_photo_url, profile_photo_urls, medical_file_urls,
  is_active, onboarding_complete, break_until, preference_visibility, latitude, longitude, push_token,
  notif_push_enabled, notif_new_match, notif_new_message, notif_new_like, notif_cool_down, notif_journey_updates,
  notif_email_enabled, notif_email_weekly_digest, notif_email_safety_alerts) on profiles to authenticated;

-- ─── messages: only read_at may change ───────────────────────────────────────
revoke update on messages from public, anon, authenticated;
grant update (read_at) on messages to authenticated;

-- ─── likes: the two parties are fixed ────────────────────────────────────────
-- The recipient may update a like (to pass), but not forge who sent it.
create or replace function guard_like_parties()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if (new.from_user_id, new.to_user_id) is distinct from (old.from_user_id, old.to_user_id) then
    raise exception 'like parties cannot change' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists likes_guard_parties on likes;
create trigger likes_guard_parties
  before update on likes
  for each row execute function guard_like_parties();

-- ─── public_profiles ─────────────────────────────────────────────────────────
-- Drop every overload first: get_browse_profiles depends on the view.
do $$ declare f regprocedure; begin
  for f in select oid::regprocedure from pg_proc where pronamespace = 'public'::regnamespace
           and proname in ('get_browse_profiles', 'get_thread_list') loop
    execute format('drop function %s', f);
  end loop;
end $$;
drop view if exists public_profiles;
-- security_invoker = false bypasses profiles RLS on purpose: only safe columns are exposed.
create view public_profiles
with (security_invoker = false) as
select
  id,
  case when is_anonymous is false then first_name end as first_name,
  display_name,
  is_anonymous,
  -- synthetic date: gives the right age without revealing the birthday
  -- shortcut: checking daily shows when the age changes, store only an age if that matters
  -- the range check stops one extreme date from failing the query for everybody
  case when date_of_birth between date '1900-01-01' and current_date then
    (current_date - make_interval(years => extract(year from age(date_of_birth))::int, months => 6))::date
  end as date_of_birth,
  country,
  role,
  giver_types,
  insemination_preference,
  involvement_level,
  bio,
  prompts,
  ethnicity,
  education,
  hair_color,
  eye_color,
  blood_type,
  alcohol_frequency,
  smoking_frequency,
  drug_frequency,
  profile_photo_url,
  profile_photo_urls,
  verification_status,
  is_active,
  onboarding_complete,
  journeys_completed,
  created_at,
  updated_at
from profiles
where is_active = true
  and onboarding_complete = true;

-- The view is auto-updatable and bypasses RLS, so default grants would let anon write profiles.
revoke all on public_profiles from public, anon, authenticated;
grant select on public_profiles to authenticated;

-- ─── get_thread_list ─────────────────────────────────────────────────────────
-- One row per thread the caller is in, with last message preview and unread count.
create function get_thread_list(p_user_id uuid)
returns table (
  thread_id          uuid,
  match_id           uuid,
  other_user_id      uuid,
  last_message_content text,
  last_message_at    timestamptz,
  unread_count       bigint,
  thread_created_at  timestamptz
)
language sql
security definer
set search_path = public, pg_temp
as $$
  select
    t.id as thread_id,
    t.match_id,
    case when m.user1_id = p_user_id then m.user2_id else m.user1_id end as other_user_id,
    (
      select msg.content
      from messages msg
      where msg.thread_id = t.id
      order by msg.created_at desc
      limit 1
    ) as last_message_content,
    (
      select msg.created_at
      from messages msg
      where msg.thread_id = t.id
      order by msg.created_at desc
      limit 1
    ) as last_message_at,
    (
      select count(*)::bigint
      from messages msg
      where msg.thread_id = t.id
        and msg.sender_id != p_user_id
        and msg.read_at is null
    ) as unread_count,
    t.created_at as thread_created_at
  from threads t
  join matches m on m.id = t.match_id
  where p_user_id = auth.uid()
    and (m.user1_id = p_user_id or m.user2_id = p_user_id)
  order by coalesce(
    (
      select msg.created_at
      from messages msg
      where msg.thread_id = t.id
      order by msg.created_at desc
      limit 1
    ),
    t.created_at
  ) desc;
$$;

-- ─── get_browse_profiles ─────────────────────────────────────────────────────
-- Returns up to p_limit profiles ranked by compatibility score.
--
-- Score breakdown (max 120):
--   30  insemination preference match
--   30  involvement level proximity (30 / 20 / 10 for gap 0 / 1 / 2)
--   20  same country
--   20  combined journeys completed (≥3 → 20, ≥1 → 10)
--   10  joined within last 14 days  (new-member boost)
--    5  has a meaningful bio
--    5  not yet viewed by this user  (unseen-profile boost)
create function get_browse_profiles(
  p_user_id       uuid,
  p_giver_types   text[]  default null,
  p_insem_prefs   text[]  default null,
  p_involvement   text[]  default null,
  p_verified_only boolean default false,
  p_dob_min       date    default null,
  p_dob_max       date    default null,
  p_blocked_insem text[]  default null,
  p_blocked_inv   text[]  default null,
  p_require_age21 boolean default false,
  p_same_country  boolean default false,
  p_lat           float8  default null,
  p_lng           float8  default null,
  p_radius_km     float8  default null,
  p_limit         integer default 20,
  p_offset        integer default 0
)
returns setof public_profiles
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  me          profiles%rowtype;
  inv_order   text[] := array[
    'anonymous', 'identity_release', 'limited_contact', 'known_donor', 'co_parenting'
  ];
  cutoff_21   date := (current_date - interval '21 years')::date;
begin
  p_user_id := auth.uid();  -- the client value is ignored
  select * into me from profiles where id = p_user_id;

  return query
  with scored as (
    select
      pp.*,
      (
        -- insemination match (30 pts)
        case
          when pp.insemination_preference = 'both'
            or me.insemination_preference = 'both'       then 30
          when pp.insemination_preference
               = me.insemination_preference              then 30
          else 0
        end
        +
        -- involvement proximity (30 pts)
        case abs(
          coalesce(array_position(inv_order, pp.involvement_level), 2) -
          coalesce(array_position(inv_order, me.involvement_level), 2)
        )
          when 0 then 30
          when 1 then 20
          when 2 then 10
          else    0
        end
        +
        -- same country (20 pts)
        case
          when me.country is not null and pp.country = me.country then 20
          else 0
        end
        +
        -- combined journeys (20 pts)
        case
          when coalesce(pp.journeys_completed, 0)
             + coalesce(me.journeys_completed, 0) >= 3   then 20
          when coalesce(pp.journeys_completed, 0)
             + coalesce(me.journeys_completed, 0) >= 1   then 10
          else 0
        end
        +
        -- new-member boost (10 pts)
        case
          when pp.created_at > now() - interval '14 days' then 10
          else 0
        end
        +
        -- bio completeness (5 pts)
        case
          when pp.bio is not null and length(pp.bio) > 10 then 5
          else 0
        end
        +
        -- unseen-profile boost (5 pts)
        case
          when not exists (
            select 1 from profile_views pv
            where pv.viewer_id = p_user_id and pv.viewed_id = pp.id
          ) then 5
          else 0
        end
      ) as compat_score
    from public_profiles pp
    -- join profiles for lat/lng (not exposed via public_profiles view)
    left join profiles pr_loc on pr_loc.id = pp.id
    where
      pp.id != p_user_id

      -- exclude profiles already liked by this user
      and not exists (
        select 1 from likes l
        where l.from_user_id = p_user_id and l.to_user_id = pp.id
      )
      -- exclude users this user has blocked
      and not exists (
        select 1 from blocked_users bu
        where bu.blocker_id = p_user_id and bu.blocked_id = pp.id
      )
      -- exclude browse passes (swipe-left history)
      and not exists (
        select 1 from browse_passes bp
        where bp.from_user_id = p_user_id and bp.to_user_id = pp.id
      )

      -- role compatibility
      and (
        me.role = 'both'
        or (me.role = 'seeker' and pp.role in ('giver', 'both'))
        or (me.role = 'giver'  and pp.role in ('seeker', 'both'))
      )

      -- soft filters (null param = no filter)
      and (p_giver_types  is null or pp.giver_types && p_giver_types)
      and (p_insem_prefs  is null or pp.insemination_preference = any(p_insem_prefs))
      and (p_involvement  is null or pp.involvement_level = any(p_involvement))
      and (not p_verified_only   or pp.verification_status = 'verified')
      and (p_dob_min is null     or pp.date_of_birth >= p_dob_min)
      and (p_dob_max is null     or pp.date_of_birth <= p_dob_max)

      -- deal-breakers
      and (p_blocked_insem is null
           or pp.insemination_preference is null
           or pp.insemination_preference != all(p_blocked_insem))
      and (p_blocked_inv is null
           or pp.involvement_level is null
           or pp.involvement_level != all(p_blocked_inv))
      and (not p_require_age21 or pp.date_of_birth <= cutoff_21)
      and (not p_same_country  or me.country is null or pp.country = me.country)

      -- radius filter: skipped if any param is missing; candidates without valid coords are excluded.
      -- Candidate coords are rounded to 0.1 degree so repeated queries can't pinpoint anyone.
      and (
        p_radius_km is null or p_lat is null or p_lng is null
        or case when pr_loc.latitude between -90 and 90 and pr_loc.longitude between -180 and 180 then
          6371 * acos(
            greatest(-1.0, least(1.0,
              cos(radians(p_lat)) * cos(radians(round(pr_loc.latitude::numeric, 1)::float8))
                * cos(radians(round(pr_loc.longitude::numeric, 1)::float8) - radians(p_lng))
              + sin(radians(p_lat)) * sin(radians(round(pr_loc.latitude::numeric, 1)::float8))
            ))
          ) <= p_radius_km
        end
      )
  )
  select
    id, first_name, display_name, is_anonymous, date_of_birth, country, role, giver_types,
    insemination_preference, involvement_level, bio, prompts, ethnicity, education,
    hair_color, eye_color, blood_type, alcohol_frequency, smoking_frequency, drug_frequency,
    profile_photo_url, profile_photo_urls, verification_status, is_active, onboarding_complete,
    journeys_completed, created_at, updated_at
  from scored
  order by compat_score desc, created_at desc
  limit p_limit offset p_offset;
end;
$$;

-- ─── security definer functions: fixed search_path, no anon access ───────────
do $$ declare f regprocedure; begin
  for f in select oid::regprocedure from pg_proc where pronamespace = 'public'::regnamespace
           and proname in ('get_browse_profiles', 'get_thread_list', 'delete_my_account',
                           'handle_mutual_like', 'handle_new_message') loop
    execute format('alter function %s set search_path = public, pg_temp', f);
    execute format('revoke all on function %s from public, anon', f);
  end loop;
  for f in select oid::regprocedure from pg_proc where pronamespace = 'public'::regnamespace
           and proname in ('get_browse_profiles', 'get_thread_list', 'delete_my_account') loop
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

-- ─── medical-files: private bucket ───────────────────────────────────────────
insert into storage.buckets (id, name, public) values ('medical-files','medical-files',false)
on conflict (id) do update set public = false;
drop policy if exists "medical_files_upload" on storage.objects;
create policy "medical_files_upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'medical-files' and split_part(name,'/',1) = auth.uid()::text);
drop policy if exists "medical_files_update" on storage.objects;
create policy "medical_files_update" on storage.objects for update to authenticated
  using (bucket_id = 'medical-files' and split_part(name,'/',1) = auth.uid()::text);
drop policy if exists "medical_files_delete" on storage.objects;
create policy "medical_files_delete" on storage.objects for delete to authenticated
  using (bucket_id = 'medical-files' and split_part(name,'/',1) = auth.uid()::text);
drop policy if exists "medical_files_read" on storage.objects;
create policy "medical_files_read" on storage.objects for select to authenticated
  using (bucket_id = 'medical-files');

-- Restrictive, so it also limits any broader read policy added in the dashboard.
-- A file is readable by its owner, and by a match its owner shared it with in chat.
-- Matches both the old public-URL and the new path form of DOC_SHARE messages.
drop policy if exists "medical_files_read_guard" on storage.objects;
create policy "medical_files_read_guard" on storage.objects as restrictive for select
  using (
    bucket_id <> 'medical-files'
    or split_part(name, '/', 1) = auth.uid()::text
    or exists (
      select 1 from public.messages msg
      join public.threads t on t.id = msg.thread_id
      join public.matches m on m.id = t.match_id
      where auth.uid() in (m.user1_id, m.user2_id)
        and msg.sender_id::text = split_part(objects.name, '/', 1)
        and msg.content like 'DOC\_SHARE:%'
        and strpos(msg.content, objects.name || '"') > 0
    )
  );

-- ─── checks ──────────────────────────────────────────────────────────────────
-- Permissive policies add up, so one extra policy can undo the rules above.
-- UPDATE policies on messages are fine: the column grant limits them to read_at.
do $$ declare extra text; begin
  select string_agg(format('%s: "%s"', tablename, policyname), ', ' order by tablename, policyname) into extra
  from pg_policies
  where schemaname = 'public' and permissive = 'PERMISSIVE'
    and tablename in ('profiles', 'likes', 'matches', 'threads', 'messages')
    and not (tablename = 'messages' and cmd = 'UPDATE')
    and (tablename, policyname) not in (
      ('profiles', 'profiles_select'), ('profiles', 'profiles_insert_own'), ('profiles', 'profiles_update_own'),
      ('likes', 'likes_select_own'), ('likes', 'likes_insert_own'), ('likes', 'likes_delete_own'), ('likes', 'likes_update_pass'),
      ('matches', 'matches_select_own'),
      ('threads', 'threads_select_own'), ('threads', 'threads_insert_match'),
      ('messages', 'messages_select_own'), ('messages', 'messages_insert_own'));
  if extra is not null then
    raise exception 'Unknown access policies found (table: "policy"): %. Nothing was changed.', extra
      using hint = 'Review each one. If it is not needed, run: drop policy "policy" on table; then run this file again. If it is needed, add it to the list in this check.';
  end if;
end $$;

do $$ begin
  if (select public from storage.buckets where id = 'medical-files')
     or not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects'
                    and policyname = 'medical_files_read_guard' and permissive = 'RESTRICTIVE')
     or has_table_privilege('anon', 'public.public_profiles', 'select, insert, update, delete')
     or has_table_privilege('authenticated', 'public.public_profiles', 'insert, update, delete')
     or has_any_column_privilege('anon', 'public.profiles', 'insert, update')
     or has_column_privilege('authenticated', 'public.profiles', 'verification_status', 'insert')
     or exists (select 1 from unnest(array['verification_status', 'journeys_completed', 'email',
                                           'created_at', 'gov_id_url', 'selfie_video_url']) c
                where has_column_privilege('authenticated', 'public.profiles', c, 'update'))
     or has_column_privilege('authenticated', 'public.messages', 'content', 'update')
     or exists (select 1 from pg_proc where pronamespace = 'public'::regnamespace
                and proname in ('get_browse_profiles', 'get_thread_list', 'delete_my_account')
                and has_function_privilege('anon', oid, 'execute')) then
    raise exception 'privacy_hardening did not take effect; nothing was changed';
  end if;
end $$;

commit;
