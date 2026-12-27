alter table assistant.credentials
  drop constraint credentials_slot_check,
  add constraint credentials_slot_check check (slot in (
    'google_connect','google_tasks','google_drive','google_contacts','google_mail_send',
    'google_documents_write','google_tasks_write','todoist','notion','github','supabase',
    'spotify','plaid','sunday'
  ));
