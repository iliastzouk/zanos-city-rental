-- The notification settings that are not secret live here, so they can be
-- changed with SQL; only the Brevo API key stays an Edge Function secret.
-- No policies: only the service role (the edge function) reads it.
create table if not exists public.rental_notify_config (
  key text primary key check (key in ('sender_email', 'sender_name', 'app_url', 'test_recipient')),
  value text not null,
  updated_at timestamptz not null default now()
);
alter table public.rental_notify_config enable row level security;

insert into public.rental_notify_config (key, value) values
  ('sender_email',   'iliastzouk@gmail.com'),
  ('sender_name',    'Zanos City'),
  ('app_url',        'https://iliastzouk.github.io/zanos-city-rental/'),
  -- While this row exists every email goes to this address instead, with the
  -- real recipient in the subject. Delete the row to go live.
  ('test_recipient', 'iliastzouk@gmail.com')
on conflict (key) do update set value = excluded.value, updated_at = now();
