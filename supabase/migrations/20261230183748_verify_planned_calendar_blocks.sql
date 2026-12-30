-- Only the foreground conversation stages calendar writes. A memory extraction,
-- plan review or import must never enqueue external actions.
create table memory.plan_calendar (
    plan_id bigint primary key references memory.plans(id) on delete cascade,
    plan_version bigint not null,
    message_id bigint not null references memory.messages(id) on delete cascade,
    requested jsonb not null check (jsonb_typeof(requested) = 'array'),
    receipts jsonb not null default '[]' check (jsonb_typeof(receipts) = 'array'),
    verified_at timestamptz,
    check (verified_at is null or (jsonb_array_length(requested) > 0
        and jsonb_array_length(requested) = jsonb_array_length(receipts)))
);
create index plan_calendar_message on memory.plan_calendar(message_id);
alter table memory.plan_calendar enable row level security;
revoke all on memory.plan_calendar from public, anon, authenticated, service_role;
