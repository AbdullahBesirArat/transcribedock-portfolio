-- Default-deny pilot authorization. No identity or admission day is enabled
-- by this migration. Only an operator can change these private tables.
create table private.ai_pilot_users (
  user_id uuid primary key references auth.users(id) on delete cascade
);
create table private.ai_pilot_control (
  singleton boolean primary key default true check(singleton),
  admission_day date
);
insert into private.ai_pilot_control(singleton) values(true);
alter table private.ai_pilot_users enable row level security;
alter table private.ai_pilot_control enable row level security;
revoke all on private.ai_pilot_users,private.ai_pilot_control from public,anon,authenticated,service_role;

create function private.ai_pilot_allowed(p_user_id uuid) returns boolean
language sql stable set search_path='' as $$
  select exists(select 1 from private.ai_pilot_users u
    cross join private.ai_pilot_control c where u.user_id=p_user_id
    and c.singleton and c.admission_day=(now() at time zone 'UTC')::date)
$$;
revoke all on function private.ai_pilot_allowed(uuid) from public,anon,authenticated,service_role;

-- Only a self-access boolean is exposed, never membership or another identity.
create function public.ai_pilot_access() returns boolean
language sql stable security definer set search_path='' as $$
  select private.ai_pilot_allowed(auth.uid())
$$;
revoke all on function public.ai_pilot_access() from public,anon,authenticated,service_role;
grant execute on function public.ai_pilot_access() to authenticated;

-- Keep the existing reservation/settlement implementations intact, behind
-- private entry points with no caller grants. Public wrappers are mandatory.
alter function public.enqueue_ai_job(uuid,text,uuid) set schema private;
alter function private.enqueue_ai_job(uuid,text,uuid) rename to ai_pilot_enqueue_job_base;
alter function public.enqueue_ai_notes(uuid,text,uuid,jsonb,boolean) set schema private;
alter function private.enqueue_ai_notes(uuid,text,uuid,jsonb,boolean) rename to ai_pilot_enqueue_notes_base;
alter function public.read_ai_job(uuid) set schema private;
alter function private.read_ai_job(uuid) rename to ai_pilot_read_job_base;
alter function public.latest_ai_notes(uuid) set schema private;
alter function private.latest_ai_notes(uuid) rename to ai_pilot_latest_notes_base;
alter function public.cancel_ai_job(uuid) set schema private;
alter function private.cancel_ai_job(uuid) rename to ai_pilot_cancel_job_base;
alter function public.acquire_ai_job(uuid) set schema private;
alter function private.acquire_ai_job(uuid) rename to ai_pilot_acquire_job_base;
alter function public.heartbeat_ai_job(uuid,uuid) set schema private;
alter function private.heartbeat_ai_job(uuid,uuid) rename to ai_pilot_heartbeat_job_base;
revoke all on function private.ai_pilot_enqueue_job_base(uuid,text,uuid),
  private.ai_pilot_enqueue_notes_base(uuid,text,uuid,jsonb,boolean),
  private.ai_pilot_read_job_base(uuid),private.ai_pilot_latest_notes_base(uuid),
  private.ai_pilot_cancel_job_base(uuid),private.ai_pilot_acquire_job_base(uuid),
  private.ai_pilot_heartbeat_job_base(uuid,uuid) from public,anon,authenticated,service_role;

create function public.enqueue_ai_job(p_transcript_id uuid,p_expected_revision text,p_idempotency_key uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if not private.ai_pilot_allowed(auth.uid()) then raise exception 'ai_disabled'; end if;
  return private.ai_pilot_enqueue_job_base(p_transcript_id,p_expected_revision,p_idempotency_key);
end $$;
create function public.enqueue_ai_notes(p_transcript_id uuid,p_expected_revision text,
  p_idempotency_key uuid,p_options jsonb,p_force boolean default false)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if not private.ai_pilot_allowed(auth.uid()) then raise exception 'ai_disabled'; end if;
  return private.ai_pilot_enqueue_notes_base(p_transcript_id,p_expected_revision,p_idempotency_key,p_options,p_force);
end $$;
create function public.read_ai_job(p_job_id uuid) returns jsonb
language sql stable security definer set search_path='' as $$
  select case when private.ai_pilot_allowed(auth.uid()) then private.ai_pilot_read_job_base(p_job_id) else null end
$$;
create function public.latest_ai_notes(p_transcript_id uuid) returns jsonb
language sql stable security definer set search_path='' as $$
  select case when private.ai_pilot_allowed(auth.uid()) then private.ai_pilot_latest_notes_base(p_transcript_id) else null end
$$;
create function public.cancel_ai_job(p_job_id uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare result jsonb;
begin
  -- Owners retain cancellation authority after expiry/revocation, but receive
  -- no pilot content. Cancellation can only reduce the spending exposure.
  result:=private.ai_pilot_cancel_job_base(p_job_id);
  if not private.ai_pilot_allowed(auth.uid()) then return null; end if;
  return result;
end $$;
create function public.acquire_ai_job(p_claim_token uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare result jsonb; j public.ai_jobs;
begin
  result:=private.ai_pilot_acquire_job_base(p_claim_token);
  if result is null then return null; end if;
  select * into j from public.ai_jobs where id=(result->>'id')::uuid;
  if not private.ai_pilot_allowed(j.user_id) or j.budget_day<>(now() at time zone 'UTC')::date then
    -- No provider dispatch has happened; release the reservation without I/O.
    update private.ai_attempts set settled_at=now(),outcome='CANCELLED',cost_micro_usd=0,
      conservative_charge=false where job_id=j.id and attempt=j.attempts;
    perform private.ai_close(j.id,'CANCELLED','ai_cancelled');
    return null;
  end if;
  return result;
end $$;
create function public.heartbeat_ai_job(p_job_id uuid,p_claim_token uuid) returns boolean
language plpgsql security definer set search_path='' as $$
begin
  if not exists(select 1 from public.ai_jobs j where j.id=p_job_id
    and private.ai_pilot_allowed(j.user_id) and j.budget_day=(now() at time zone 'UTC')::date)
    then return false; end if;
  return private.ai_pilot_heartbeat_job_base(p_job_id,p_claim_token);
end $$;
-- open_ai_dispatch already invokes the public heartbeat; the worker also
-- invokes it immediately before each window. Settlement remains available
-- after expiry so in-flight charges can never disappear from accounting.
revoke all on function public.enqueue_ai_job(uuid,text,uuid),
  public.enqueue_ai_notes(uuid,text,uuid,jsonb,boolean),public.read_ai_job(uuid),
  public.latest_ai_notes(uuid),public.cancel_ai_job(uuid),public.acquire_ai_job(uuid),
  public.heartbeat_ai_job(uuid,uuid) from public,anon,authenticated,service_role;
grant execute on function public.enqueue_ai_job(uuid,text,uuid),
  public.enqueue_ai_notes(uuid,text,uuid,jsonb,boolean),public.read_ai_job(uuid),
  public.latest_ai_notes(uuid),public.cancel_ai_job(uuid) to authenticated;
grant execute on function public.acquire_ai_job(uuid),public.heartbeat_ai_job(uuid,uuid) to service_role;

-- Restrictive policies AND with the existing owner/revision policies. Direct
-- REST table reads cannot bypass the RPC wrappers, even with a valid session.
create policy ai_jobs_pilot_only on public.ai_jobs as restrictive for select to authenticated
  using((select public.ai_pilot_access()));
create policy ai_results_pilot_only on public.ai_results as restrictive for select to authenticated
  using((select public.ai_pilot_access()));
