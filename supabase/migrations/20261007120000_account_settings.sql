-- S02: installation is additive; deletion occurs only on deliberate owner request.
alter table public.profiles add column display_name text
  check (display_name is null or (char_length(display_name) between 1 and 80 and display_name = btrim(display_name) and display_name !~ '[[:cntrl:]]'));

create table public.account_deletion_requests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid unique,
  state text not null default 'CLEANING_MEDIA' check (state in ('CLEANING_MEDIA','FINALIZING_AUTH','COMPLETED')),
  requested_at timestamptz not null default now(),
  completed_at timestamptz,
  attempt_count integer not null default 0 check (attempt_count >= 0),
  error_code text check (error_code in ('FINALIZER_FAILED')),
  check ((state = 'COMPLETED' and user_id is null and completed_at is not null)
    or (state <> 'COMPLETED' and user_id is not null and completed_at is null))
);
alter table public.account_deletion_requests enable row level security;
revoke all on public.account_deletion_requests from public, anon, authenticated, service_role;
grant select on public.account_deletion_requests to authenticated;
create policy deletion_read_own on public.account_deletion_requests for select to authenticated
  using (user_id = (select auth.uid()));

create function public.account_is_active() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.profiles where id = auth.uid())
    and not exists (select 1 from public.account_deletion_requests where user_id = auth.uid());
$$;
revoke all on function public.account_is_active() from public, anon, authenticated, service_role;
grant execute on function public.account_is_active() to authenticated;
create policy profile_active_update on public.profiles as restrictive for update to authenticated
  using (public.account_is_active()) with check (public.account_is_active());
create policy deleting_storage_insert on storage.objects as restrictive for insert to authenticated
  with check (public.account_is_active());
create policy deleting_storage_update on storage.objects as restrictive for update to authenticated
  using (public.account_is_active()) with check (public.account_is_active());

create function private.fence_account_job() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' then
    -- Same lock as request: inserts cannot commit after the deletion inventory.
    perform 1 from public.profiles where id = new.user_id for update;
    if not found or exists (select 1 from public.account_deletion_requests where user_id = new.user_id) then
      raise exception 'account_deleting' using errcode = '42501';
    end if;
  elsif old.deleted_at is not null and exists (select 1 from public.account_deletion_requests where user_id=old.user_id) then
    raise exception 'job_deleted' using errcode = '42501';
  end if;
  return new;
end;
$$;
revoke all on function private.fence_account_job() from public, anon, authenticated, service_role;
create trigger account_job_fence before insert or update on public.transcription_jobs
  for each row execute function private.fence_account_job();

-- TUS/Storage commits share the profile lock, closing the inventory-vs-upload race.
create function private.fence_account_storage() returns trigger
language plpgsql security definer set search_path = '' as $$
declare u uuid; prefix text := split_part(new.name,'/',1);
begin
  if new.bucket_id='user-media' and prefix ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then
    u := prefix::uuid;
  elsif new.owner_id ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then
    u := new.owner_id::uuid;
  else return new; end if;
  perform 1 from public.profiles where id=u for update;
  if not found or exists(select 1 from public.account_deletion_requests where user_id=u) then
    raise exception 'account_deleting' using errcode='42501';
  end if;
  return new;
end;
$$;
revoke all on function private.fence_account_storage() from public, anon, authenticated, service_role;
create trigger account_storage_fence before insert or update on storage.objects
  for each row execute function private.fence_account_storage();

create function private.fence_account_billing() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  perform 1 from public.profiles where id=new.user_id for update;
  if exists (select 1 from public.account_deletion_requests where user_id=new.user_id) then
    raise exception 'account_deleting' using errcode='42501';
  end if;
  return new;
end;
$$;
revoke all on function private.fence_account_billing() from public, anon, authenticated, service_role;
create trigger account_billing_customer_fence before insert or update on public.billing_customers
  for each row execute function private.fence_account_billing();
create trigger account_billing_subscription_fence before insert or update on public.billing_subscriptions
  for each row execute function private.fence_account_billing();
create trigger account_checkout_fence before insert or update on private.billing_checkout_intents
  for each row execute function private.fence_account_billing();

-- Deletion is a terminal system cancellation, not a retryable provider failure.
insert into private.job_status_transitions(from_status,to_status)
select s, 'FAILED'::public.job_status from unnest(enum_range(null::public.job_status)) s
where s not in ('COMPLETED','FAILED') on conflict do nothing;

create function public.request_account_deletion(p_confirmation text) returns uuid
language plpgsql security definer set search_path = '' as $$
declare u uuid := auth.uid(); r uuid; j public.transcription_jobs; a public.job_attempts;
begin
  if u is null then raise exception 'not_authenticated'; end if;
  if p_confirmation is distinct from 'DELETE' then raise exception 'confirmation_required'; end if;
  -- AMR is signed by GoTrue, unlike user_metadata, query params or client flags.
  if not exists (select 1 from jsonb_array_elements(coalesce(auth.jwt()->'amr','[]'::jsonb)) m
    where m->>'method' in ('password','otp','oauth')
    and (m->>'timestamp')::bigint between extract(epoch from now())::bigint - 300 and extract(epoch from now())::bigint + 5)
  then raise exception 'recent_auth_required'; end if;
  perform 1 from public.profiles where id = u for update;
  if not found then raise exception 'not_authenticated'; end if;
  select id into r from public.account_deletion_requests where user_id = u;
  if r is not null then return r; end if;
  if exists (select 1 from public.billing_customers where user_id=u)
     or exists (select 1 from public.billing_subscriptions where user_id=u)
     or exists (select 1 from private.billing_checkout_intents where user_id=u) then
    raise exception 'billing_resolution_required';
  end if;
  for j in select * from public.transcription_jobs where user_id=u order by id for update loop
      for a in select * from public.job_attempts where job_id=j.id and outcome='RUNNING' for update loop
        perform private.close_execution(a.id,'ABANDONED','ACCOUNT_DELETION','BUDGET',true);
      end loop;
      perform private.neutralize_claim(j.id);
      update private.provider_gate g set state='OPEN',probe_execution_id=null,probe_started_at=null,
        blocked_until=greatest(coalesce(blocked_until,now()),now()+interval '30 seconds'),updated_at=now()
        where g.state='HALF_OPEN' and exists (select 1 from public.job_attempts attempt_row where attempt_row.job_id=j.id and attempt_row.execution_id=g.probe_execution_id);
    if j.deleted_at is null then
      if j.status not in ('COMPLETED','FAILED') then
        perform private.transition_job(j.id,'FAILED','system','account_deletion','ACCOUNT_DELETION');
      end if;
      delete from public.transcripts where job_id=j.id and user_id=u;
      update public.media_assets set retention_due_at=now() where job_id=j.id and media_deleted_at is null;
      update public.transcription_jobs set deleted_at=now() where id=j.id;
    end if;
  end loop;
  insert into public.account_deletion_requests(user_id) values(u) returning id into r;
  return r;
end;
$$;
revoke all on function public.request_account_deletion(text) from public, anon, authenticated, service_role;
grant execute on function public.request_account_deletion(text) to authenticated;

create function public.prepare_account_finalization() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare r public.account_deletion_requests;
begin
  select * into r from public.account_deletion_requests d
    where d.state <> 'COMPLETED' and d.requested_at < now() - interval '2 minutes'
    and not exists (select 1 from public.media_assets where user_id=d.user_id and media_deleted_at is null)
    and not exists (select 1 from storage.objects where owner_id=d.user_id::text or (bucket_id='user-media' and split_part(name,'/',1)=d.user_id::text))
    and not exists (select 1 from public.billing_customers where user_id=d.user_id)
    and not exists (select 1 from public.billing_subscriptions where user_id=d.user_id)
    and not exists (select 1 from private.billing_checkout_intents where user_id=d.user_id)
    order by requested_at for update skip locked limit 1;
  if r.id is null then return null; end if;
  update public.account_deletion_requests set state='FINALIZING_AUTH',attempt_count=attempt_count+1,error_code=null where id=r.id;
  return jsonb_build_object('id',r.id,'user_id',r.user_id);
end;
$$;
create function public.finish_account_finalization(p_request_id uuid, p_failed boolean default false) returns void
language plpgsql security definer set search_path = '' as $$
declare r public.account_deletion_requests;
begin
  select * into r from public.account_deletion_requests where id=p_request_id for update;
  if r.id is null or r.state='COMPLETED' then return; end if;
  if p_failed then
    update public.account_deletion_requests set error_code='FINALIZER_FAILED' where id=r.id;
  elsif r.state='FINALIZING_AUTH' and not exists(select 1 from auth.users where id=r.user_id) then
    update public.account_deletion_requests set state='COMPLETED',user_id=null,completed_at=now(),error_code=null where id=r.id;
  else raise exception 'auth_deletion_not_verified'; end if;
end;
$$;
revoke all on function public.prepare_account_finalization() from public, anon, authenticated, service_role;
revoke all on function public.finish_account_finalization(uuid,boolean) from public, anon, authenticated, service_role;
grant execute on function public.prepare_account_finalization() to service_role;
grant execute on function public.finish_account_finalization(uuid,boolean) to service_role;

-- Preserve append-only ledgers during normal operation. Permit only the parent
-- FK cascade after the verified account saga reaches Auth finalization.
create or replace function private.guard_job_attempts_write() returns trigger
language plpgsql set search_path = '' as $$
begin
  if tg_op='DELETE' then
    if pg_trigger_depth()>1
       and not exists(select 1 from public.transcription_jobs where id=old.job_id)
       and exists(select 1 from public.account_deletion_requests where user_id=old.user_id and state='FINALIZING_AUTH') then
      return old;
    end if;
    raise exception 'job_attempts_append_only' using errcode='42501';
  end if;
  if (new.id,new.job_id,new.user_id,new.acquisition_id,new.execution_number,new.execution_id,new.started_at)
     is distinct from (old.id,old.job_id,old.user_id,old.acquisition_id,old.execution_number,old.execution_id,old.started_at) then
    raise exception 'job_attempts_identity_immutable' using errcode='42501';
  end if;
  if old.outcome<>'RUNNING' and new.outcome is distinct from old.outcome then raise exception 'job_attempts_already_settled' using errcode='42501'; end if;
  if old.outcome<>'RUNNING' and (new.counts_toward_retry_limit is distinct from old.counts_toward_retry_limit
    or new.classification is distinct from old.classification or new.failure_code is distinct from old.failure_code or new.ended_at is distinct from old.ended_at) then
    raise exception 'job_attempts_already_settled' using errcode='42501';
  end if;
  return new;
end;
$$;
create or replace function private.guard_japr_write() returns trigger
language plpgsql set search_path = '' as $$
begin
  if tg_op='DELETE' then
    if pg_trigger_depth()>1 and not exists(select 1 from public.job_attempts where id=old.job_attempt_id) then return old; end if;
    raise exception 'provider_request_append_only' using errcode='42501';
  end if;
  if (new.id,new.job_attempt_id,new.request_index,new.chunk_index,new.provider,new.provider_model,new.started_at)
    is distinct from (old.id,old.job_attempt_id,old.request_index,old.chunk_index,old.provider,old.provider_model,old.started_at) then
    raise exception 'provider_request_identity_immutable' using errcode='42501';
  end if;
  if old.outcome<>'RUNNING' then raise exception 'provider_request_already_closed' using errcode='42501'; end if;
  return new;
end;
$$;
