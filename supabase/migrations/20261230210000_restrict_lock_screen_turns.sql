-- Keep the mode immutable across retries. An older host must reject a locked
-- request before enqueueing it, since its only voice path has the owner's tools.
alter table assistant.turns drop constraint turns_mode_check;
alter table assistant.turns add constraint turns_mode_check
  check (mode in ('talk','morning','quick','quick_schedule'));

create or replace function public.assistant_client_v4(p_user uuid,p_device uuid,p_action text,p_args jsonb default '{}')
returns jsonb language plpgsql security invoker set search_path='' as $$
declare result jsonb; wanted text; old_mode text;
begin
  perform 1 from assistant.owner where user_id=p_user for update;
  if not found then raise exception 'account_denied' using errcode='42501'; end if;
  if p_action <> 'register' then perform assistant.require_device(p_user,p_device); end if;
  if p_action='submit' then
    wanted := coalesce(p_args->>'mode','talk');
    if wanted in ('quick','quick_schedule') then
      if length(p_args->>'text') > 1200 or not exists (
        select 1 from assistant.host where lease_until>clock_timestamp()
          and capabilities->'quick_voice'='true'::jsonb
      ) then raise exception 'invalid_request' using errcode='22023'; end if;
    elsif wanted not in ('talk','morning') then
      raise exception 'invalid_request' using errcode='22023';
    end if;
    select mode into old_mode from assistant.turns where user_id=p_user and client_message_id=(p_args->>'client_message_id')::uuid;
    if found and old_mode <> wanted then raise exception 'idempotency_conflict'; end if;
  end if;
  result := public.assistant_client_v3(p_user,p_device,p_action,p_args);
  if p_action='submit' then update assistant.turns set mode=wanted where id=(result->>'turn_id')::uuid; end if;
  return result;
end $$;
revoke all on function public.assistant_client_v4(uuid,uuid,text,jsonb) from public,anon,authenticated;
grant execute on function public.assistant_client_v4(uuid,uuid,text,jsonb) to service_role;
