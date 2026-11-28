-- A repeatedly failing Auth deletion must not starve other cleaned accounts.
-- Preserve every cleanup/billing/grace check; prioritize least-attempted work.
create or replace function public.prepare_account_finalization() returns jsonb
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
    order by attempt_count, requested_at for update skip locked limit 1;
  if r.id is null then return null; end if;
  update public.account_deletion_requests set state='FINALIZING_AUTH',attempt_count=attempt_count+1,error_code=null where id=r.id;
  return jsonb_build_object('id',r.id,'user_id',r.user_id);
end;
$$;
revoke all on function public.prepare_account_finalization() from public, anon, authenticated, service_role;
grant execute on function public.prepare_account_finalization() to service_role;
