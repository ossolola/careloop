-- CareLoop: staff sessions for the dashboard (December 2026)
-- The PIN is now only checked once, at sign-in. After that the dashboard uses a session token that ends
-- after 30 minutes without activity, or 8 hours after sign-in, whichever comes first. Safe to run more than once.

create table if not exists staff_sessions (
  token       text primary key,
  staff_id    text not null references practitioners(id),
  created_at  timestamptz not null default now(),
  last_seen   timestamptz not null default now(),
  ended_at    timestamptz
);
create index if not exists staff_sessions_staff_idx on staff_sessions (staff_id);
alter table staff_sessions enable row level security;

insert into settings (key, value) values
  ('session_idle_minutes', '30'),
  ('session_max_hours', '8')
on conflict (key) do nothing;

select count(*) as sessions_table_ready from staff_sessions;
