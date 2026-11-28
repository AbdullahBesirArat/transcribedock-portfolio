-- S18-B — invite-only private beta: one-time, expiring, email-bound invitations.
--
-- Additive. Design and rollout: docs/plans/s18-b-transcription-quotas.md.
--   * Installed with invite_only = false: applying this migration changes no
--     signup or sign-in behaviour. Existing accounts are never touched.
--   * When invite_only is on, every new auth.users row (email signup, admin
--     create, OAuth first sign-in) must carry a valid invitation token in its
--     signup metadata. The check runs inside the insert's own transaction, so
--     an account and the redemption of its invitation commit together or not
--     at all. The token is removed from the metadata before the row is stored.
--   * Only a SHA-256 hash of the token is stored. Before redemption the
--     invitation is bound to a hash of the invitee's email; on redemption that
--     hash is cleared and only the new account id remains.
--   * At most max_beta_accounts invited accounts exist at once. Issuance and
--     redemption both take the settings-row lock, so racing signups cannot
--     exceed it. A deleted invited account frees its place.

create table private.beta_access_settings (
  singleton boolean primary key default true check (singleton),
  invite_only boolean not null default false,
  max_beta_accounts integer not null default 5 check (max_beta_accounts between 1 and 1000),
  updated_at timestamptz not null default now()
);
insert into private.beta_access_settings default values;

create table private.beta_invitations (
  id uuid primary key default gen_random_uuid(),
  token_hash bytea not null unique check (octet_length(token_hash) = 32),
  email_hash bytea check (octet_length(email_hash) = 32),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  revoked_at timestamptz,
  redeemed_at timestamptz,
  -- No foreign key: the account row does not exist yet when the BEFORE INSERT
  -- trigger redeems, and a deleted account must free its place, not cascade.
  redeemed_user_id uuid,
  constraint beta_invitation_window check (expires_at > created_at),
  constraint beta_invitation_redemption check ((redeemed_at is null) = (redeemed_user_id is null)),
  constraint beta_invitation_email check ((redeemed_at is null) = (email_hash is not null)),
  constraint beta_invitation_final check (revoked_at is null or redeemed_at is null)
);
-- One outstanding invitation per address; issuance revokes an expired one first.
create unique index beta_invitations_outstanding_email
  on private.beta_invitations (email_hash)
  where redeemed_at is null and revoked_at is null;
create index beta_invitations_redeemed_user
  on private.beta_invitations (redeemed_user_id) where redeemed_user_id is not null;

-- Content-free record of every operator action. Never holds a token or email.
create table private.beta_access_audit (
  id bigint generated always as identity primary key,
  changed_at timestamptz not null default now(),
  actor text not null default current_user,
  action text not null check (action in ('configure', 'invitation_created', 'invitation_revoked')),
  invitation_id uuid,
  changes jsonb not null,
  reason text not null check (char_length(reason) between 3 and 200)
);

alter table private.beta_access_settings enable row level security;
alter table private.beta_invitations enable row level security;
alter table private.beta_access_audit enable row level security;
revoke all on private.beta_access_settings, private.beta_invitations, private.beta_access_audit
  from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------
create function private.beta_email_hash(p_email text)
returns bytea
language sql immutable set search_path = ''
as $$ select extensions.digest(lower(btrim(p_email)), 'sha256') $$;

-- Invited accounts that still exist.
create function private.beta_member_count()
returns integer
language sql stable security definer set search_path = ''
as $$
  select count(*)::integer
    from private.beta_invitations i
   where i.redeemed_user_id is not null
     and exists (select 1 from auth.users u where u.id = i.redeemed_user_id)
$$;

create function private.beta_outstanding_count()
returns integer
language sql stable security definer set search_path = ''
as $$
  select count(*)::integer
    from private.beta_invitations i
   where i.redeemed_at is null and i.revoked_at is null and i.expires_at > now()
$$;

-- ---------------------------------------------------------------------------
-- Redemption at account creation
-- ---------------------------------------------------------------------------
-- Every refusal raises the same code, so the response cannot tell a wrong
-- token from an expired, revoked, used or differently addressed one.
create function private.redeem_beta_invitation()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_settings private.beta_access_settings;
  v_token text := new.raw_user_meta_data ->> 'beta_invite_token';
  v_invitation private.beta_invitations;
begin
  -- The token is a credential: it is never stored, whatever the mode.
  if new.raw_user_meta_data ? 'beta_invite_token' then
    new.raw_user_meta_data := new.raw_user_meta_data - 'beta_invite_token';
  end if;

  -- Open signup takes no lock, so it behaves exactly as before this migration.
  select * into v_settings from private.beta_access_settings;
  if v_settings.singleton is null then
    -- Lost configuration fails closed rather than silently opening signup.
    raise exception 'beta_access_unavailable' using errcode = 'P0001';
  end if;
  if not v_settings.invite_only then
    return new;
  end if;
  -- Serializes redemptions with each other and with issuance, so the member
  -- count below is exact.
  select * into v_settings from private.beta_access_settings for update;
  if not v_settings.invite_only then
    return new;
  end if;

  if v_token is null or v_token !~ '^tdbi_[0-9a-f]{64}$' or new.email is null then
    raise exception 'beta_invitation_invalid' using errcode = 'P0001';
  end if;

  select * into v_invitation from private.beta_invitations i
   where i.token_hash = extensions.digest(v_token, 'sha256')
   for update;
  if v_invitation.id is null
     or v_invitation.redeemed_at is not null
     or v_invitation.revoked_at is not null
     or v_invitation.expires_at <= now()
     or v_invitation.email_hash is distinct from private.beta_email_hash(new.email) then
    raise exception 'beta_invitation_invalid' using errcode = 'P0001';
  end if;

  if private.beta_member_count() >= v_settings.max_beta_accounts then
    raise exception 'beta_full' using errcode = 'P0001';
  end if;

  update private.beta_invitations
     set redeemed_at = now(), redeemed_user_id = new.id, email_hash = null
   where id = v_invitation.id;
  return new;
end;
$$;

create trigger beta_invitation_redemption
before insert on auth.users
for each row execute function private.redeem_beta_invitation();

-- GoTrue writes the signup metadata again with an UPDATE after the insert, and a
-- user may update their own metadata later, so the token is stripped there too.
-- This never redeems: redemption happens only when the account is created.
create function private.strip_beta_invite_token()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if new.raw_user_meta_data ? 'beta_invite_token' then
    new.raw_user_meta_data := new.raw_user_meta_data - 'beta_invite_token';
  end if;
  return new;
end;
$$;

create trigger beta_invitation_token_strip
before update of raw_user_meta_data on auth.users
for each row execute function private.strip_beta_invite_token();

-- ---------------------------------------------------------------------------
-- Public signup mode (anonymous callers decide whether to ask for a code)
-- ---------------------------------------------------------------------------
create function public.beta_signup_mode()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('invite_only', coalesce(
    (select s.invite_only from private.beta_access_settings s where s.singleton), true))
$$;

-- ---------------------------------------------------------------------------
-- Operator functions (database owner only; audited)
-- ---------------------------------------------------------------------------
create function private.configure_beta_access(p_changes jsonb, p_reason text)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_key text;
  v_settings private.beta_access_settings;
begin
  if p_changes is null or jsonb_typeof(p_changes) <> 'object' or p_changes = '{}'::jsonb then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;
  for v_key in select jsonb_object_keys(p_changes) loop
    if v_key not in ('invite_only', 'max_beta_accounts') then
      raise exception 'invalid_request' using errcode = 'P0001';
    end if;
  end loop;
  select * into v_settings from private.beta_access_settings for update;
  if v_settings.singleton is null then
    insert into private.beta_access_settings default values;
    select * into v_settings from private.beta_access_settings for update;
  end if;
  v_settings := jsonb_populate_record(v_settings, p_changes);
  update private.beta_access_settings s set
    invite_only = v_settings.invite_only,
    max_beta_accounts = v_settings.max_beta_accounts,
    updated_at = now()
   where s.singleton;
  insert into private.beta_access_audit (action, changes, reason)
  values ('configure', p_changes, p_reason);
  return (select to_jsonb(s) - 'singleton' from private.beta_access_settings s);
end;
$$;

-- Returns the token exactly once; only its hash is kept. Deliver it to the
-- invitee out of band together with the address it is bound to.
create function private.create_beta_invitation(p_email text, p_valid_hours integer, p_reason text)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_settings private.beta_access_settings;
  v_token text := 'tdbi_' || encode(extensions.gen_random_bytes(32), 'hex');
  v_email_hash bytea;
  v_invitation private.beta_invitations;
begin
  if p_email is null or btrim(p_email) !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'
     or p_valid_hours is null or p_valid_hours not between 1 and 336 then
    raise exception 'invalid_request' using errcode = 'P0001';
  end if;
  v_email_hash := private.beta_email_hash(p_email);

  select * into v_settings from private.beta_access_settings for update;
  if v_settings.singleton is null then
    raise exception 'beta_access_unavailable' using errcode = 'P0001';
  end if;

  update private.beta_invitations set revoked_at = now()
   where email_hash = v_email_hash and redeemed_at is null and revoked_at is null
     and expires_at <= now();
  if exists (select 1 from private.beta_invitations i
              where i.email_hash = v_email_hash and i.redeemed_at is null and i.revoked_at is null) then
    raise exception 'beta_invitation_outstanding' using errcode = 'P0001';
  end if;
  if private.beta_member_count() + private.beta_outstanding_count() >= v_settings.max_beta_accounts then
    raise exception 'beta_full' using errcode = 'P0001';
  end if;

  insert into private.beta_invitations (token_hash, email_hash, expires_at)
  values (extensions.digest(v_token, 'sha256'), v_email_hash,
          now() + make_interval(hours => p_valid_hours))
  returning * into v_invitation;
  insert into private.beta_access_audit (action, invitation_id, changes, reason)
  values ('invitation_created', v_invitation.id,
          jsonb_build_object('expires_at', v_invitation.expires_at), p_reason);
  return jsonb_build_object('invitation_id', v_invitation.id, 'token', v_token,
                            'expires_at', v_invitation.expires_at);
end;
$$;

create function private.revoke_beta_invitation(p_invitation_id uuid, p_reason text)
returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update private.beta_invitations set revoked_at = now()
   where id = p_invitation_id and redeemed_at is null and revoked_at is null;
  if not found then
    return false;
  end if;
  insert into private.beta_access_audit (action, invitation_id, changes, reason)
  values ('invitation_revoked', p_invitation_id, '{}'::jsonb, p_reason);
  return true;
end;
$$;

-- Counts and invitation states only: no token, email or email hash.
create function private.beta_access_report()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object(
    'settings', (select to_jsonb(s) - 'singleton' from private.beta_access_settings s),
    'members', private.beta_member_count(),
    'outstanding_invitations', private.beta_outstanding_count(),
    'invitations', coalesce((
      select jsonb_agg(jsonb_build_object(
               'invitation_id', i.id, 'created_at', i.created_at, 'expires_at', i.expires_at,
               'state', case
                 when i.redeemed_at is not null then 'redeemed'
                 when i.revoked_at is not null then 'revoked'
                 when i.expires_at <= now() then 'expired'
                 else 'outstanding' end,
               'redeemed_user_id', i.redeemed_user_id)
             order by i.created_at desc)
        from private.beta_invitations i), '[]'::jsonb))
$$;

-- ---------------------------------------------------------------------------
-- Privileges
-- ---------------------------------------------------------------------------
revoke all on function private.beta_email_hash(text), private.beta_member_count(),
  private.beta_outstanding_count(), private.redeem_beta_invitation(),
  private.strip_beta_invite_token(),
  private.configure_beta_access(jsonb, text),
  private.create_beta_invitation(text, integer, text),
  private.revoke_beta_invitation(uuid, text), private.beta_access_report()
  from public, anon, authenticated, service_role;

revoke all on function public.beta_signup_mode() from public, anon, authenticated, service_role;
grant execute on function public.beta_signup_mode() to anon, authenticated;
