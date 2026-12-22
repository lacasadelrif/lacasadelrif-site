-- La Casa del Rif staff app — complete, re-runnable initial setup
-- Safe to run again if some objects already exist from an earlier partial attempt.
-- Run in Supabase SQL Editor as project owner.

create extension if not exists pgcrypto;

do $$ begin
  create type public.staff_role as enum ('manager', 'waiter', 'kitchen');
exception when duplicate_object then null;
end $$;

do $$ begin
  create type public.order_status as enum ('new', 'preparing', 'ready', 'served', 'cancelled');
exception when duplicate_object then null;
end $$;

do $$ begin
  create type public.order_type as enum ('dine_in', 'takeaway');
exception when duplicate_object then null;
end $$;

create table if not exists public.staff_profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null,
  role public.staff_role not null,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.restaurant_tables (
  id bigint generated always as identity primary key,
  table_number integer not null unique check (table_number > 0),
  active boolean not null default true
);

create table if not exists public.orders (
  id uuid primary key default gen_random_uuid(),
  order_number bigint generated always as identity unique,
  order_type public.order_type not null default 'dine_in',
  table_number integer,
  status public.order_status not null default 'new',
  notes text,
  created_by uuid not null references public.staff_profiles(user_id),
  accepted_by uuid references public.staff_profiles(user_id),
  prepared_by uuid references public.staff_profiles(user_id),
  completed_by uuid references public.staff_profiles(user_id),
  served_by uuid references public.staff_profiles(user_id),
  created_at timestamptz not null default now(),
  accepted_at timestamptz,
  preparation_started_at timestamptz,
  ready_at timestamptz,
  served_at timestamptz,
  updated_at timestamptz not null default now(),
  constraint dine_in_requires_table check (order_type <> 'dine_in' or table_number is not null)
);

create table if not exists public.order_items (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete cascade,
  item_name text not null,
  quantity integer not null check (quantity > 0),
  unit_price numeric(10,2) not null default 0 check (unit_price >= 0),
  notes text,
  created_at timestamptz not null default now()
);

create table if not exists public.order_events (
  id bigint generated always as identity primary key,
  order_id uuid not null references public.orders(id) on delete cascade,
  actor_id uuid references public.staff_profiles(user_id),
  event_type text not null,
  from_status public.order_status,
  to_status public.order_status,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create index if not exists orders_status_created_idx on public.orders(status, created_at);
create index if not exists orders_created_by_idx on public.orders(created_by, created_at desc);
create index if not exists order_items_order_id_idx on public.order_items(order_id);
create index if not exists order_events_order_id_created_idx on public.order_events(order_id, created_at);

create or replace function public.current_staff_role()
returns public.staff_role
language sql
stable
security definer
set search_path = ''
as $$
  select sp.role
  from public.staff_profiles sp
  where sp.user_id = (select auth.uid()) and sp.active = true
  limit 1
$$;

create or replace function public.set_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists orders_set_updated_at on public.orders;
create trigger orders_set_updated_at
before update on public.orders
for each row execute function public.set_updated_at();

create or replace function public.log_order_activity()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    insert into public.order_events(order_id, actor_id, event_type, to_status)
    values (new.id, (select auth.uid()), 'created', new.status);
    return new;
  end if;

  if new.status is distinct from old.status then
    insert into public.order_events(order_id, actor_id, event_type, from_status, to_status)
    values (new.id, (select auth.uid()), 'status_changed', old.status, new.status);
  end if;

  if new.accepted_by is distinct from old.accepted_by and new.accepted_by is not null then
    insert into public.order_events(order_id, actor_id, event_type, details)
    values (new.id, (select auth.uid()), 'accepted', jsonb_build_object('employee_id', new.accepted_by));
  end if;

  if new.prepared_by is distinct from old.prepared_by and new.prepared_by is not null then
    insert into public.order_events(order_id, actor_id, event_type, details)
    values (new.id, (select auth.uid()), 'preparation_started', jsonb_build_object('employee_id', new.prepared_by));
  end if;

  if new.completed_by is distinct from old.completed_by and new.completed_by is not null then
    insert into public.order_events(order_id, actor_id, event_type, details)
    values (new.id, (select auth.uid()), 'completed', jsonb_build_object('employee_id', new.completed_by));
  end if;

  if new.served_by is distinct from old.served_by and new.served_by is not null then
    insert into public.order_events(order_id, actor_id, event_type, details)
    values (new.id, (select auth.uid()), 'served', jsonb_build_object('employee_id', new.served_by));
  end if;

  return new;
end;
$$;

drop trigger if exists orders_log_activity on public.orders;
create trigger orders_log_activity
after insert or update on public.orders
for each row execute function public.log_order_activity();

alter table public.staff_profiles enable row level security;
alter table public.restaurant_tables enable row level security;
alter table public.orders enable row level security;
alter table public.order_items enable row level security;
alter table public.order_events enable row level security;

-- Rebuild policies by name so this script can safely be re-run.
drop policy if exists "staff read own or manager reads all" on public.staff_profiles;
drop policy if exists "manager manages staff profiles" on public.staff_profiles;
drop policy if exists "staff read active tables" on public.restaurant_tables;
drop policy if exists "manager manages tables" on public.restaurant_tables;
drop policy if exists "staff read orders" on public.orders;
drop policy if exists "waiter or manager creates orders" on public.orders;
drop policy if exists "kitchen or manager updates orders" on public.orders;
drop policy if exists "waiter or manager marks served" on public.orders;
drop policy if exists "staff read order items" on public.order_items;
drop policy if exists "waiter or manager adds order items" on public.order_items;
drop policy if exists "waiter or manager updates order items" on public.order_items;
drop policy if exists "manager deletes order items" on public.order_items;
drop policy if exists "staff reads order events" on public.order_events;

create policy "staff read own or manager reads all"
on public.staff_profiles for select to authenticated
using (user_id = (select auth.uid()) or (select public.current_staff_role()) = 'manager');

create policy "manager manages staff profiles"
on public.staff_profiles for all to authenticated
using ((select public.current_staff_role()) = 'manager')
with check ((select public.current_staff_role()) = 'manager');

create policy "staff read active tables"
on public.restaurant_tables for select to authenticated
using (active = true or (select public.current_staff_role()) = 'manager');

create policy "manager manages tables"
on public.restaurant_tables for all to authenticated
using ((select public.current_staff_role()) = 'manager')
with check ((select public.current_staff_role()) = 'manager');

create policy "staff read orders"
on public.orders for select to authenticated
using ((select public.current_staff_role()) is not null);

create policy "waiter or manager creates orders"
on public.orders for insert to authenticated
with check (
  created_by = (select auth.uid())
  and (select public.current_staff_role()) in ('waiter', 'manager')
);

create policy "staff read order items"
on public.order_items for select to authenticated
using (exists (
  select 1 from public.orders o
  where o.id = order_id and (select public.current_staff_role()) is not null
));

create policy "waiter or manager adds order items"
on public.order_items for insert to authenticated
with check (
  (select public.current_staff_role()) in ('waiter', 'manager')
  and exists (select 1 from public.orders o where o.id = order_id and o.status = 'new')
);

create policy "waiter or manager updates order items"
on public.order_items for update to authenticated
using ((select public.current_staff_role()) in ('waiter', 'manager'))
with check ((select public.current_staff_role()) in ('waiter', 'manager'));

create policy "manager deletes order items"
on public.order_items for delete to authenticated
using ((select public.current_staff_role()) = 'manager');

create policy "staff reads order events"
on public.order_events for select to authenticated
using ((select public.current_staff_role()) is not null);

-- Explicit grants; RLS policies remain the actual row-level gate.
grant usage on schema public to authenticated;
grant select on public.staff_profiles, public.restaurant_tables, public.orders, public.order_items, public.order_events to authenticated;
grant insert on public.orders, public.order_items to authenticated;
grant update on public.order_items to authenticated;
grant delete on public.order_items to authenticated;

create or replace function public.transition_order(p_order_id uuid, p_action text)
returns public.orders
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_role public.staff_role;
  v_order public.orders;
  v_uid uuid := (select auth.uid());
begin
  select sp.role into v_role
  from public.staff_profiles sp
  where sp.user_id = v_uid and sp.active = true;

  if v_role is null then
    raise exception 'Active staff account required';
  end if;

  select * into v_order from public.orders where id = p_order_id for update;
  if not found then raise exception 'Order not found'; end if;

  if p_action = 'accept' then
    if v_role not in ('kitchen','manager') then raise exception 'Not allowed'; end if;
    if v_order.status <> 'new' then raise exception 'Order is not new'; end if;
    update public.orders set accepted_by=v_uid, accepted_at=now()
      where id=p_order_id returning * into v_order;
  elsif p_action = 'start' then
    if v_role not in ('kitchen','manager') then raise exception 'Not allowed'; end if;
    if v_order.status not in ('new','preparing') then raise exception 'Order cannot be started'; end if;
    update public.orders
      set status='preparing',
          accepted_by=coalesce(accepted_by,v_uid),
          accepted_at=coalesce(accepted_at,now()),
          prepared_by=v_uid,
          preparation_started_at=coalesce(preparation_started_at,now())
      where id=p_order_id returning * into v_order;
  elsif p_action = 'ready' then
    if v_role not in ('kitchen','manager') then raise exception 'Not allowed'; end if;
    if v_order.status <> 'preparing' then raise exception 'Order is not being prepared'; end if;
    update public.orders set status='ready', completed_by=v_uid, ready_at=now()
      where id=p_order_id returning * into v_order;
  elsif p_action = 'served' then
    if v_role not in ('waiter','manager') then raise exception 'Not allowed'; end if;
    if v_order.status <> 'ready' then raise exception 'Order is not ready'; end if;
    update public.orders set status='served', served_by=v_uid, served_at=now()
      where id=p_order_id returning * into v_order;
  elsif p_action = 'cancel' then
    if v_role <> 'manager' then raise exception 'Manager only'; end if;
    if v_order.status in ('served','cancelled') then raise exception 'Order cannot be cancelled'; end if;
    update public.orders set status='cancelled' where id=p_order_id returning * into v_order;
  else
    raise exception 'Unknown action';
  end if;

  return v_order;
end;
$$;

revoke all on function public.transition_order(uuid,text) from public;
grant execute on function public.transition_order(uuid,text) to authenticated;

-- Add tables to Realtime publication only if they are not already present.
do $$ begin
  alter publication supabase_realtime add table public.orders;
exception when duplicate_object then null;
end $$;
do $$ begin
  alter publication supabase_realtime add table public.order_items;
exception when duplicate_object then null;
end $$;
do $$ begin
  alter publication supabase_realtime add table public.order_events;
exception when duplicate_object then null;
end $$;

-- Done. Create Auth users first, then insert their matching staff_profiles rows.
