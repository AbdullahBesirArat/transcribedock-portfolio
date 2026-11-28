-- Phase 7 B1/B2 — durable claim lease.
--
-- Design notes:
--   * Additive only. Phase 5 objects are not edited: claim_transcription_job
--     keeps its exact text, including its ON CONFLICT clause. The lease is
--     installed by trigger instead, so a re-claim can never inherit a previous
--     execution's expiry and look instantly stale.
--   * The lease lives in the PRIVATE claim store, not on public.transcription_jobs.
--     Heartbeats therefore touch no public row, fire no status guard, and emit
--     no job_events. claimed_at on the public table stays exactly as Phase 5
--     defined it.
--   * The refresh trigger is deliberately NARROW (B2). A lease may only be
--     minted when a genuinely new execution/claim is installed. Heartbeat,
--     neutralization and retention cleanup must never mint one.

alter table private.transcription_job_claims
  add column heartbeat_at timestamptz not null default now(),
  add column claim_expires_at timestamptz not null default now() + interval '120 seconds',
  add column lease_seconds integer not null default 120
    check (lease_seconds between 30 and 1800),
  -- Operator label only. Never the claim token, never a credential.
  add column worker_id text
    check (worker_id is null or worker_id ~ '^[a-z0-9][a-z0-9_.-]{0,63}$'),
  add column neutralized_at timestamptz;

comment on column private.transcription_job_claims.claim_expires_at is
  'Database-authoritative lease deadline. Ownership is decided here, never by a worker clock.';
comment on column private.transcription_job_claims.neutralized_at is
  'Set when a terminal job keeps its claim row for audit but its token has been made unusable.';

create index transcription_job_claims_expiry_idx
  on private.transcription_job_claims (claim_expires_at);

create function private.refresh_claim_lease()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.heartbeat_at := now();
  new.claim_expires_at := now() + make_interval(secs => new.lease_seconds);
  return new;
end;
$$;

revoke execute on function private.refresh_claim_lease() from public, anon, authenticated, service_role;

-- A brand new claim row is always a new execution.
create trigger transcription_job_claims_refresh_lease_insert
  before insert on private.transcription_job_claims
  for each row
  execute function private.refresh_claim_lease();

-- On UPDATE, only a genuinely new execution/claim mints a lease:
--   * execution_id or claim_token_hash changed  -> a different execution owns it;
--   * neutralized_at is null                    -> excludes neutralization, which
--     also rewrites claim_token_hash but must leave the expired lease expired.
-- Heartbeat updates touch neither column, so they never reach this trigger.
create trigger transcription_job_claims_refresh_lease_update
  before update on private.transcription_job_claims
  for each row
  when (
    new.neutralized_at is null
    and (
      new.execution_id is distinct from old.execution_id
      or new.claim_token_hash is distinct from old.claim_token_hash
    )
  )
  execute function private.refresh_claim_lease();

-- ---------------------------------------------------------------------------
-- Claim settlement primitives
-- ---------------------------------------------------------------------------

-- Requeue paths delete the row outright: nothing can inherit a stale lease and
-- no token exists afterwards. A later re-claim inserts a fresh row.
create function private.discard_claim(p_job_id uuid)
returns void
language sql
set search_path = ''
as $$
  delete from private.transcription_job_claims where job_id = p_job_id;
$$;

revoke execute on function private.discard_claim(uuid) from public, anon, authenticated, service_role;

-- Terminal paths keep the row for audit (public.transcripts.execution_id refers
-- to it) but make the capability unusable. The digest is taken over a UUID that
-- is generated inline and immediately discarded, so no party anywhere holds a
-- preimage: this creates no hidden usable token.
create function private.neutralize_claim(p_job_id uuid)
returns void
language plpgsql
set search_path = ''
as $$
begin
  update private.transcription_job_claims
     set claim_token_hash = private.claim_token_hash(gen_random_uuid()),
         claim_expires_at = claimed_at,
         neutralized_at = now()
   where job_id = p_job_id
     and neutralized_at is null;
end;
$$;

revoke execute on function private.neutralize_claim(uuid) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- public.renew_transcription_claim — heartbeat
-- ---------------------------------------------------------------------------
-- Compare-and-set on (token, execution, worker status). Returns valid:false
-- rather than raising, so a superseded worker gets an answer it can act on
-- instead of a transport-shaped error it might retry.
create function public.renew_transcription_claim(
  p_job_id uuid,
  p_claim_token uuid,
  p_lease_seconds integer default 120
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_claim private.transcription_job_claims;
  v_status public.job_status;
begin
  if p_job_id is null or p_claim_token is null
     or p_lease_seconds is null or p_lease_seconds not between 30 and 1800 then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;

  select j.status into v_status
    from public.transcription_jobs j
   where j.id = p_job_id;

  if v_status is null or not (v_status = any (private.worker_job_statuses())) then
    return jsonb_build_object('valid', false, 'reason', 'job_not_executing');
  end if;

  update private.transcription_job_claims c
     set heartbeat_at = now(),
         lease_seconds = p_lease_seconds,
         claim_expires_at = now() + make_interval(secs => p_lease_seconds)
   where c.job_id = p_job_id
     and c.neutralized_at is null
     and c.claim_token_hash = private.claim_token_hash(p_claim_token)
  returning c.* into v_claim;

  if v_claim.job_id is null then
    return jsonb_build_object('valid', false, 'reason', 'claim_superseded');
  end if;

  return jsonb_build_object(
    'valid', true,
    'job_id', v_claim.job_id,
    'execution_id', v_claim.execution_id,
    'claim_expires_at', v_claim.claim_expires_at,
    'lease_seconds', v_claim.lease_seconds,
    'status', v_status
  );
end;
$$;

revoke execute on function public.renew_transcription_claim(uuid, uuid, integer)
  from public, anon, authenticated;
grant execute on function public.renew_transcription_claim(uuid, uuid, integer) to service_role;
