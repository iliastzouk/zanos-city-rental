-- Email notifications: an outbox the database fills, drained once a day
-- by the rental-notify edge function, which sends one digest per recipient.
--
-- Tenant is told about: a new one-off payment (not the rows of a recurring
-- rent series, which are created all at once when a tenancy starts), a new
-- document, a new message from the owner.
-- Owner is told about: a payment the tenant declares paid, a new maintenance
-- request, a new message from the tenant.
-- Nobody is told about their own action.

-- ---------------------------------------------------------------- prefs
create table if not exists public.rental_notification_prefs (
  user_id uuid primary key references auth.users(id) on delete cascade,
  email_enabled boolean not null default true,
  lang text not null default 'en' check (lang in ('el', 'en')),
  updated_at timestamptz not null default now()
);

alter table public.rental_notification_prefs enable row level security;

create policy "own prefs select" on public.rental_notification_prefs
  for select using (user_id = auth.uid());
create policy "own prefs insert" on public.rental_notification_prefs
  for insert with check (user_id = auth.uid());
create policy "own prefs update" on public.rental_notification_prefs
  for update using (user_id = auth.uid()) with check (user_id = auth.uid());

-- ---------------------------------------------------------------- outbox
create table if not exists public.rental_notifications (
  id uuid primary key default gen_random_uuid(),
  property_id uuid references public.rental_properties(id) on delete cascade,
  recipient_id uuid not null references auth.users(id) on delete cascade,
  kind text not null check (kind in
    ('payment_new', 'document_new', 'message_new', 'payment_declared', 'maintenance_new')),
  payload jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  claimed_at timestamptz,
  sent_at timestamptz,
  attempts int not null default 0,
  last_error text
);

create index if not exists rental_notifications_pending
  on public.rental_notifications (recipient_id, created_at) where sent_at is null;

-- Only the edge function (service role) reads or writes it.
alter table public.rental_notifications enable row level security;

-- ---------------------------------------------------------------- helpers
create or replace function public.rental_notify_enqueue(
  p_property uuid, p_recipient uuid, p_kind text, p_payload jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_recipient is null or p_recipient = auth.uid() then return; end if;
  insert into rental_notifications (property_id, recipient_id, kind, payload)
  values (p_property, p_recipient, p_kind, p_payload);
end $$;

create or replace function public.rental_notify_owners(
  p_property uuid, p_kind text, p_payload jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare r record;
begin
  for r in select user_id from rental_property_members
           where property_id = p_property and role = 'owner' loop
    perform rental_notify_enqueue(p_property, r.user_id, p_kind, p_payload);
  end loop;
end $$;

revoke all on function public.rental_notify_enqueue(uuid, uuid, text, jsonb) from public, anon, authenticated;
revoke all on function public.rental_notify_owners(uuid, text, jsonb) from public, anon, authenticated;

-- ---------------------------------------------------------------- triggers
create or replace function public.rental_notify_trg()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  ten rental_tenancies%rowtype;
begin
  if tg_table_name = 'rental_payments' then
    select * into ten from rental_tenancies where id = new.tenancy_id;
    if tg_op = 'INSERT' and new.series_id is null and new.status = 'pending' then
      perform rental_notify_enqueue(ten.property_id, ten.tenant_user_id, 'payment_new',
        jsonb_build_object('category', new.category, 'amount', new.amount, 'due_date', new.due_date));
    elsif tg_op = 'UPDATE' and old.tenant_marked_paid_at is null and new.tenant_marked_paid_at is not null then
      perform rental_notify_owners(ten.property_id, 'payment_declared',
        jsonb_build_object('category', new.category, 'amount', new.amount, 'due_date', new.due_date,
                           'tenant_name', ten.tenant_name));
    end if;

  elsif tg_table_name = 'rental_documents' then
    if new.tenancy_id is not null then
      select * into ten from rental_tenancies where id = new.tenancy_id;
    else
      select * into ten from rental_tenancies
       where property_id = new.property_id and status = 'active' limit 1;
    end if;
    if ten.id is not null then
      perform rental_notify_enqueue(ten.property_id, ten.tenant_user_id, 'document_new',
        jsonb_build_object('title', new.title, 'category', new.category));
    end if;

  elsif tg_table_name = 'rental_messages' then
    select * into ten from rental_tenancies where id = new.tenancy_id;
    if new.author_id is not distinct from ten.tenant_user_id then
      perform rental_notify_owners(ten.property_id, 'message_new',
        jsonb_build_object('from', ten.tenant_name));
    else
      perform rental_notify_enqueue(ten.property_id, ten.tenant_user_id, 'message_new',
        jsonb_build_object('from', 'owner'));
    end if;

  elsif tg_table_name = 'rental_maintenance_requests' then
    select * into ten from rental_tenancies where id = new.tenancy_id;
    perform rental_notify_owners(ten.property_id, 'maintenance_new',
      jsonb_build_object('title', new.title, 'priority', new.priority, 'tenant_name', ten.tenant_name));
  end if;
  return null;
end $$;

revoke all on function public.rental_notify_trg() from public, anon, authenticated;

create trigger rental_notify_payments
  after insert or update of tenant_marked_paid_at on public.rental_payments
  for each row execute function public.rental_notify_trg();
create trigger rental_notify_documents
  after insert on public.rental_documents
  for each row execute function public.rental_notify_trg();
create trigger rental_notify_messages
  after insert on public.rental_messages
  for each row execute function public.rental_notify_trg();
create trigger rental_notify_maintenance
  after insert on public.rental_maintenance_requests
  for each row execute function public.rental_notify_trg();

-- ---------------------------------------------------------------- draining
-- The edge function takes a batch with this, so two overlapping runs never
-- send the same row twice. A claim older than 10 minutes counts as abandoned
-- (the run crashed) and the row is taken again; after 5 failed attempts a row
-- is left for a person to look at.
create or replace function public.rental_notify_claim()
returns setof public.rental_notifications
language sql security definer set search_path = public as $$
  update rental_notifications n set claimed_at = now(), attempts = n.attempts + 1
   where n.id in (
     select id from rental_notifications
      where sent_at is null and attempts < 5
        and (claimed_at is null or claimed_at < now() - interval '10 minutes')
      order by created_at
      limit 200
      for update skip locked)
  returning n.*;
$$;

revoke all on function public.rental_notify_claim() from public, anon, authenticated;
grant execute on function public.rental_notify_claim() to service_role;
