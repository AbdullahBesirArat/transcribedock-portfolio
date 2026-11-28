-- Phase 2 — public.profiles + RLS + trigger functions.
--
-- Design notes:
--   * profiles.id is the user's auth.users.id (FK, ON DELETE CASCADE).
--   * Rows are created exclusively by the on_auth_user_created trigger.
--     There is no app-level INSERT/DELETE policy; profile deletion happens
--     via cascade when auth.users is deleted.
--   * The trigger function is SECURITY DEFINER with an empty search_path
--     and fully schema-qualifies every relation. It lives in a non-exposed
--     `private` schema and has EXECUTE revoked from public/anon/
--     authenticated so it cannot be called through the Data API.
--   * The updated_at trigger function is SECURITY INVOKER with an empty
--     search_path. It does not need elevated privileges.

-- ---------------------------------------------------------------------------
-- private schema
-- ---------------------------------------------------------------------------
create schema if not exists private;

-- The Data API only exposes schemas listed in api.schemas in config.toml
-- ("public", "graphql_public"), but we defense-in-depth revoke anyway.
revoke usage on schema private from public;
revoke usage on schema private from anon;
revoke usage on schema private from authenticated;

-- ---------------------------------------------------------------------------
-- public.profiles
-- ---------------------------------------------------------------------------
create table public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

comment on table public.profiles is
  'Per-user profile row. Created by an auth.users AFTER INSERT trigger. Owner-only RLS.';

-- ---------------------------------------------------------------------------
-- updated_at trigger function (SECURITY INVOKER, empty search_path)
-- ---------------------------------------------------------------------------
create function public.set_updated_at()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

create trigger profiles_set_updated_at
before update on public.profiles
for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------------
-- auth-user profile creation trigger (SECURITY DEFINER, empty search_path)
-- ---------------------------------------------------------------------------
create function private.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  -- Fully schema-qualify every relation. ON CONFLICT DO NOTHING is
  -- deliberate defensive idempotency for the rare re-fire case; PK
  -- uniqueness alone would raise, not silently succeed.
  insert into public.profiles (id)
  values (new.id)
  on conflict (id) do nothing;
  return new;
end;
$$;

-- Explicitly revoke execute on the elevated function from every role that
-- could potentially reach it. Only the auth.users trigger fires it.
revoke execute on function private.handle_new_user() from public;
revoke execute on function private.handle_new_user() from anon;
revoke execute on function private.handle_new_user() from authenticated;

create trigger on_auth_user_created
after insert on auth.users
for each row execute function private.handle_new_user();

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------
alter table public.profiles enable row level security;

-- Owner may read their own profile.
create policy "profiles_select_own"
on public.profiles
for select
to authenticated
using ((select auth.uid()) = id);

-- Owner may update their own profile. WITH CHECK re-asserts the ownership
-- invariant so a row cannot be updated into being owned by someone else.
create policy "profiles_update_own"
on public.profiles
for update
to authenticated
using ((select auth.uid()) = id)
with check ((select auth.uid()) = id);

-- No INSERT policy: rows are created only by the auth.users trigger.
-- No DELETE policy: rows are removed only by the ON DELETE CASCADE from
--                   auth.users.
-- No anon policy: profiles are not readable without an authenticated
--                 session.
