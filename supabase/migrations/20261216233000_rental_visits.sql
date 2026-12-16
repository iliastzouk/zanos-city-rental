-- When the tenant last used the app. Supabase keeps no login history here
-- (auth.audit_log_entries stays empty), only the open sessions, so:
--   * the app records each time it is opened (at most one row per 10 minutes);
--   * rental_tenant_activity() gives the owner those visits together with the
--     sign-ins still visible in auth.sessions, which cover the time before this.
create table if not exists public.rental_visits (
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  property_id uuid not null references public.rental_properties(id) on delete cascade,
  role text not null,
  visited_at timestamptz not null default now(),
  user_agent text
);
create index if not exists rental_visits_property on public.rental_visits (property_id, visited_at desc);

alter table public.rental_visits enable row level security;
create policy "owner reads visits" on public.rental_visits
  for select using (rental_is_property_owner(property_id));

create or replace function public.rental_record_visit(p_user_agent text)
returns void language plpgsql security definer set search_path = public as $$
declare m record;
begin
  if auth.uid() is null then return; end if;
  for m in select property_id, role from rental_property_members where user_id = auth.uid() loop
    if not exists (select 1 from rental_visits
                    where user_id = auth.uid() and property_id = m.property_id
                      and visited_at > now() - interval '10 minutes') then
      insert into rental_visits (user_id, property_id, role, user_agent)
      values (auth.uid(), m.property_id, m.role, left(p_user_agent, 300));
    end if;
  end loop;
end $$;
revoke all on function public.rental_record_visit(text) from public, anon;
grant execute on function public.rental_record_visit(text) to authenticated;

-- Owner only: the tenants' visits and sign-ins for one property, newest first.
create or replace function public.rental_tenant_activity(p_property uuid)
returns table (kind text, at timestamptz, last_active timestamptz, tenant_name text, user_agent text)
language plpgsql security definer set search_path = public, auth as $$
begin
  if not rental_is_property_owner(p_property) then return; end if;
  return query
  with tenants as (
    select distinct t.tenant_user_id uid, t.tenant_name name
      from rental_tenancies t
     where t.property_id = p_property and t.tenant_user_id is not null)
  select 'visit'::text, v.visited_at, null::timestamptz, te.name, v.user_agent
    from rental_visits v join tenants te on te.uid = v.user_id
   where v.property_id = p_property
  union all
  select 'sign_in'::text, s.created_at, coalesce(s.refreshed_at::timestamptz, s.updated_at), te.name, s.user_agent
    from auth.sessions s join tenants te on te.uid = s.user_id
  order by 2 desc
  limit 100;
end $$;
revoke all on function public.rental_tenant_activity(uuid) from public, anon;
grant execute on function public.rental_tenant_activity(uuid) to authenticated;
