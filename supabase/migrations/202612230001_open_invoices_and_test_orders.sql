-- Add open invoices, preparation batches, and a safe order-creation RPC.
-- Existing orders are preserved. Run once in Supabase SQL Editor.

alter table public.orders
  add column if not exists invoice_status text not null default 'open';

do $$ begin
  alter table public.orders
    add constraint orders_invoice_status_check
    check (invoice_status in ('open','paid','cancelled'));
exception when duplicate_object then null;
end $$;

create table if not exists public.order_batches (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete cascade,
  batch_number integer not null check (batch_number > 0),
  status public.order_status not null default 'new',
  created_at timestamptz not null default now(),
  unique(order_id, batch_number)
);

alter table public.order_items
  add column if not exists batch_id uuid references public.order_batches(id) on delete set null;

create index if not exists order_batches_order_idx
  on public.order_batches(order_id, batch_number);
create index if not exists order_items_batch_idx
  on public.order_items(batch_id);

alter table public.order_batches enable row level security;

drop policy if exists "staff read order batches" on public.order_batches;
create policy "staff read order batches"
on public.order_batches for select to authenticated
using ((select public.current_staff_role()) is not null);

grant select on public.order_batches to authenticated;

create or replace function public.create_staff_order(
  p_order_type public.order_type,
  p_table_number integer,
  p_items jsonb,
  p_notes text default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_role public.staff_role;
  v_order_id uuid;
  v_batch_id uuid;
  v_batch_number integer;
  v_item jsonb;
  v_name text;
  v_qty integer;
  v_price numeric(10,2);
begin
  select role into v_role
  from public.staff_profiles
  where user_id = v_uid and active = true;

  if v_role is null or v_role not in ('waiter','manager') then
    raise exception 'Only waiter or manager can create orders';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Add at least one item';
  end if;
  if p_order_type = 'dine_in' then
    if p_table_number is null then raise exception 'Table number is required'; end if;
    if not exists (select 1 from public.restaurant_tables where table_number=p_table_number and active=true) then
      raise exception 'Table is not active or does not exist';
    end if;
  elsif p_order_type = 'takeaway' then
    p_table_number := null;
  end if;

  insert into public.orders(order_type,table_number,status,notes,created_by,invoice_status)
  values (p_order_type,p_table_number,'new',p_notes,v_uid,'open')
  returning id into v_order_id;

  v_batch_number := 1;
  insert into public.order_batches(order_id,batch_number,status)
  values (v_order_id,v_batch_number,'new')
  returning id into v_batch_id;

  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_name := nullif(btrim(v_item->>'item_name'),'');
    v_qty := (v_item->>'quantity')::integer;
    v_price := (v_item->>'unit_price')::numeric;
    if v_name is null or v_qty is null or v_qty < 1 or v_price is null or v_price < 0 then
      raise exception 'Invalid item name, quantity, or price';
    end if;
    insert into public.order_items(order_id,batch_id,item_name,quantity,unit_price,notes)
    values (v_order_id,v_batch_id,v_name,v_qty,v_price,nullif(v_item->>'notes',''));
  end loop;

  return v_order_id;
end;
$$;

revoke all on function public.create_staff_order(public.order_type,integer,jsonb,text) from public;
grant execute on function public.create_staff_order(public.order_type,integer,jsonb,text) to authenticated;

create or replace function public.transition_order_batch(p_batch_id uuid, p_action text)
returns public.order_batches
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_role public.staff_role;
  v_batch public.order_batches;
  v_order_id uuid;
  v_parent_status public.order_status;
begin
  select role into v_role
  from public.staff_profiles
  where user_id=v_uid and active=true;
  if v_role is null then raise exception 'Active staff account required'; end if;

  select * into v_batch from public.order_batches where id=p_batch_id for update;
  if not found then raise exception 'Batch not found'; end if;

  select id into v_order_id from public.orders
  where id=v_batch.order_id and invoice_status='open' for update;
  if not found then raise exception 'Invoice is not open'; end if;

  if p_action='start' then
    if v_role not in ('kitchen','manager') then raise exception 'Not allowed'; end if;
    if v_batch.status <> 'new' then raise exception 'Batch is not new'; end if;
    update public.order_batches set status='preparing' where id=p_batch_id returning * into v_batch;
  elsif p_action='ready' then
    if v_role not in ('kitchen','manager') then raise exception 'Not allowed'; end if;
    if v_batch.status <> 'preparing' then raise exception 'Batch is not being prepared'; end if;
    update public.order_batches set status='ready' where id=p_batch_id returning * into v_batch;
  elsif p_action='served' then
    if v_role not in ('waiter','manager') then raise exception 'Not allowed'; end if;
    if v_batch.status <> 'ready' then raise exception 'Batch is not ready'; end if;
    update public.order_batches set status='served' where id=p_batch_id returning * into v_batch;
  else
    raise exception 'Unknown action';
  end if;

  select case
    when bool_and(status='served') then 'served'::public.order_status
    when bool_or(status='preparing') then 'preparing'::public.order_status
    when bool_and(status in ('ready','served')) then 'ready'::public.order_status
    else 'new'::public.order_status
  end into v_parent_status
  from public.order_batches where order_id=v_order_id;

  update public.orders set status=v_parent_status,
    preparation_started_at=case when v_parent_status='preparing' then coalesce(preparation_started_at,now()) else preparation_started_at end,
    ready_at=case when v_parent_status='ready' then now() else ready_at end,
    served_at=case when v_parent_status='served' then now() else served_at end
  where id=v_order_id;

  return v_batch;
end;
$$;

revoke all on function public.transition_order_batch(uuid,text) from public;
grant execute on function public.transition_order_batch(uuid,text) to authenticated;

do $$ begin
  alter publication supabase_realtime add table public.order_batches;
exception when duplicate_object then null;
end $$;
