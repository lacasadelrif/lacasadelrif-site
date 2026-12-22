-- La Casa del Rif staff app: initial database schema
-- Run this file in Supabase SQL Editor. Never put service-role keys or PINs here.

create extension if not exists pgcrypto;

create type public.staff_role as enum ('manager', 'waiter', 'kitchen');
create type public.order_status as enum ('new', 'preparing', 'ready', 'served', 'cancelled');
create type public.order_type as enum ('dine_in', 'takeaway');

create table public.staff_profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null,
  role public.staff_role not null,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table public.restaurant_tables (
  id bigint generated always as identity primary key,
  table_number integer not null unique check (table_number > 0),
  active boolean not null default true
);

create table public.orders (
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

create table public.order_items (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete cascade,
  item_name text not null,
  quantity integer not null check (quantity > 0),
  unit_price numeric(10,2) not null default 0 check (unit_price >= 0),
  notes text,
  created_at timestamptz not null default now()
);

create table public.order_events (
  id bigint generated always as identity primary key,
  order_id uuid not null references public.orders(id) on delete cascade,
  actor_id uuid references public.staff_profiles(user_id),
  event_type text not null,
  from_status public.order_status,
  to_status public.order_status,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create index orders_status_created_idx on public.orders(status, created_at);
create index orders_created_by_idx on public.orders(created_by, created_at desc);
create index order_items_order_id_idx on public.order_items(order_id);
create index order_events_order_id_created_idx on public.order_events(order_id, created_at);

create or replace function public.current_staff_role()
returns public.staff_role
language sql
stable
security definer
set search_path = ''
as $$
  select role from public.staff_profiles
  where user_id = (select auth.uid()) and active = true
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

  return new;
end;
$$;

create trigger orders_log_activity
after insert or update on public.orders
for each row execute function public.log_order_activity();

alter table public.staff_profiles enable row level security;
alter table public.restaurant_tables enable row level security;
alter table public.orders enable row level security;
alter table public.order_items enable row level security;
alter table public.order_events enable row level security;

-- A staff member can read their own profile; managers can read all staff.
create policy "staff read own or manager reads all"
on public.staff_profiles for select to authenticated
using (user_id = (select auth.uid()) or (select public.current_staff_role()) = 'manager');

-- Managers manage profiles. Profile creation should follow Auth user provisioning.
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

-- All active staff can see the live order board.
create policy "staff read orders"
on public.orders for select to authenticated
using ((select public.current_staff_role()) is not null);

-- Waiters and managers create orders.
create policy "waiter or manager creates orders"
on public.orders for insert to authenticated
with check (
  created_by = (select auth.uid())
  and (select public.current_staff_role()) in ('waiter', 'manager')
);

-- Kitchen and managers update workflow fields; waiters can mark served.
create policy "kitchen or manager updates orders"
on public.orders for update to authenticated
using ((select public.current_staff_role()) in ('kitchen', 'manager'))
with check ((select public.current_staff_role()) in ('kitchen', 'manager'));

create policy "waiter or manager marks served"
on public.orders for update to authenticated
using ((select public.current_staff_role()) in ('waiter', 'manager'))
with check ((select public.current_staff_role()) in ('waiter', 'manager'));

-- Order item reads follow access to the shared order board.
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

-- Events are written only by trusted database triggers.
-- Do not create client INSERT/UPDATE/DELETE policies for order_events.

-- Realtime: publish order and item changes to connected staff clients.
do $$
begin
  alter publication supabase_realtime add table public.orders;
exception when duplicate_object then null;
end $$;

do $$
begin
  alter publication supabase_realtime add table public.order_items;
exception when duplicate_object then null;
end $$;

do $$
begin
  alter publication supabase_realtime add table public.order_events;
exception when duplicate_object then null;
end $$;

-- Starter table rows can be inserted by the manager after the first account is provisioned.
