alter table assistant.device_commands
  drop constraint device_commands_command_check,
  add constraint device_commands_command_check check (
    jsonb_typeof(command) = 'object' and
    coalesce(command->>'action' in ('places','route','location','location_reminder','browser'), false)
  );
