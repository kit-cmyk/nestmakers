-- Kindred — behavioural signal tables for the ranked browse feed.
-- get_browse_profiles itself is in migrations/privacy_hardening.sql.
-- Run in the Supabase SQL editor AFTER schema.sql.
-- Safe to re-run: all statements are idempotent.

-- ─── profile_views ───────────────────────────────────────────────────────────
-- Each row records that viewer_id opened the detail page for viewed_id.
-- Used as a ranking signal: unseen profiles get a +5 boost in get_browse_profiles.
create table if not exists profile_views (
  id              uuid default uuid_generate_v4() primary key,
  viewer_id       uuid references profiles(id) on delete cascade not null,
  viewed_id       uuid references profiles(id) on delete cascade not null,
  first_viewed_at timestamptz default now() not null,
  last_viewed_at  timestamptz default now() not null,
  unique(viewer_id, viewed_id)
);

alter table profile_views enable row level security;

drop policy if exists "profile_views_select_own" on profile_views;
create policy "profile_views_select_own" on profile_views
  for select using (viewer_id = auth.uid());

drop policy if exists "profile_views_insert_own" on profile_views;
create policy "profile_views_insert_own" on profile_views
  for insert with check (viewer_id = auth.uid());

drop policy if exists "profile_views_update_own" on profile_views;
create policy "profile_views_update_own" on profile_views
  for update using (viewer_id = auth.uid());

-- ─── browse_passes ───────────────────────────────────────────────────────────
-- Persists swipe-left decisions so passed profiles never resurface.
create table if not exists browse_passes (
  id           uuid default uuid_generate_v4() primary key,
  from_user_id uuid references profiles(id) on delete cascade not null,
  to_user_id   uuid references profiles(id) on delete cascade not null,
  created_at   timestamptz default now() not null,
  unique(from_user_id, to_user_id)
);

alter table browse_passes enable row level security;

drop policy if exists "browse_passes_insert_own" on browse_passes;
create policy "browse_passes_insert_own" on browse_passes
  for insert with check (from_user_id = auth.uid());

drop policy if exists "browse_passes_select_own" on browse_passes;
create policy "browse_passes_select_own" on browse_passes
  for select using (from_user_id = auth.uid());

-- ─── record_profile_view ─────────────────────────────────────────────────────
-- Fire-and-forget from the profile detail screen.
-- Uses auth.uid() so the client never needs to pass the viewer ID.
create or replace function record_profile_view(p_viewed_id uuid)
returns void
language plpgsql
security invoker
as $$
begin
  insert into profile_views (viewer_id, viewed_id, last_viewed_at)
  values (auth.uid(), p_viewed_id, now())
  on conflict (viewer_id, viewed_id)
  do update set last_viewed_at = now();
end;
$$;

grant execute on function record_profile_view(uuid) to authenticated;
