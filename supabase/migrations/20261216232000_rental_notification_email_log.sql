-- A record of every notification email, exactly as sent, so the owner can
-- see in the app what each person was told and when. The owner also sees
-- what is still waiting in the outbox for the next daily run.
create table if not exists public.rental_notification_emails (
  id uuid primary key default gen_random_uuid(),
  property_id uuid references public.rental_properties(id) on delete cascade,
  recipient_id uuid references auth.users(id) on delete set null,
  sent_to text not null,
  subject text not null,
  body_text text not null,
  is_test boolean not null default false,
  provider_message_id text,
  sent_at timestamptz not null default now()
);

create index if not exists rental_notification_emails_property
  on public.rental_notification_emails (property_id, sent_at desc);

alter table public.rental_notification_emails enable row level security;
create policy "owner reads email log" on public.rental_notification_emails
  for select using (rental_is_property_owner(property_id));

alter table public.rental_notifications
  add column if not exists email_id uuid references public.rental_notification_emails(id) on delete set null;

create policy "owner reads outbox" on public.rental_notifications
  for select using (rental_is_property_owner(property_id));
