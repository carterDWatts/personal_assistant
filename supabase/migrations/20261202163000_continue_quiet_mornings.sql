alter table assistant.turns drop constraint turns_invocation_check;
alter table assistant.turns add constraint turns_invocation_check
 check (invocation in ('morning','review','connection','morning_continue'));

alter function public.assistant_client(uuid,uuid,text,jsonb) rename to assistant_client_before_morning_pause;
revoke all on function public.assistant_client_before_morning_pause(uuid,uuid,text,jsonb) from public,anon,authenticated;
create function public.assistant_client(p_user uuid,p_device uuid,p_action text,p_args jsonb default '{}') returns jsonb
language plpgsql security invoker set search_path='' as $$
declare prior assistant.turns; result jsonb;
begin
 if p_action <> 'continue_morning' then
  return public.assistant_client_before_morning_pause(p_user,p_device,p_action,p_args);
 end if;
 perform 1 from assistant.owner where user_id=p_user for update;
 if not found then raise exception 'account_denied' using errcode='42501'; end if;
 perform assistant.require_device(p_user,p_device);
 select * into prior from assistant.turns where user_id=p_user order by created_at desc,id desc limit 1;
 if prior.id is distinct from (p_args->>'turn_id')::uuid or prior.device_id is distinct from p_device
    or prior.status <> 'completed' or prior.finished_at < now()-interval '10 minutes'
    or prior.invocation='morning_continue' or not exists(
      select 1 from assistant.events where turn_id=prior.id and payload->>'type'='morning_pause')
 then return '{"status":"skipped"}'; end if;
 result:=public.assistant_client_before_morning_pause(p_user,p_device,'submit',jsonb_strip_nulls(jsonb_build_object(
  'client_message_id',prior.id,'text','Continue the morning review after a quiet pause.',
  'model',prior.model,'voice',case when prior.speech and p_args->'speech'='true'::jsonb then prior.voice end,
  'speech',prior.speech and coalesce(p_args->'speech'='true'::jsonb,false))));
 update assistant.turns set invocation='morning_continue' where id=(result->>'turn_id')::uuid;
 return result;
end $$;
revoke all on function public.assistant_client(uuid,uuid,text,jsonb) from public,anon,authenticated;
grant execute on function public.assistant_client(uuid,uuid,text,jsonb) to service_role;
