-- TEST ONLY: no production import path. Emulates identity context, not JWT
-- signature validation, GoTrue, Storage service, PostgREST or service-role auth.
create role anon nologin nosuperuser nobypassrls;
create role authenticated nologin nosuperuser nobypassrls;
create role service_role nologin nosuperuser nobypassrls;
create schema auth;
create table auth.users(id uuid primary key, email text, email_confirmed_at timestamptz, banned_until timestamptz, deleted_at timestamptz, raw_user_meta_data jsonb default '{}');
create function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid
$$;
grant usage on schema auth to authenticated, anon;
grant execute on function auth.uid() to authenticated, anon;
-- Only a row type is needed to compile unexercised Storage-dependent RPCs.
create schema storage;
create table storage.objects (
  id uuid primary key, bucket_id text, name text, owner_id text,
  version text, metadata jsonb, updated_at timestamptz
);

-- Supabase-managed helpers and default API grants, test cluster only.
create schema extensions;
create extension pgcrypto with schema extensions;
create function storage.foldername(name text) returns text[] language sql immutable as $$
 select (string_to_array(name, '/'))[1:array_length(string_to_array(name, '/'),1)-1]
$$;
alter table storage.objects enable row level security;
grant usage on schema storage to authenticated;
grant select, insert, update, delete on storage.objects to authenticated;
alter default privileges in schema public grant select, insert, update, delete on tables to authenticated;
