-- Tighten order workflow permissions and expose audited transitions.
-- RLS UPDATE policies are permissive (OR), so workflow writes go through this RPC only.

drop policy if exists "kitchen or manager updates orders" on public.orders;
drop policy if exists "waiter or manager marks served" on public.orders;

revoke update on public.orders from authenticated;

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
  select role into v_role
  from public.staff_profiles
  where user_id = v_uid and active = true;

  if v_role is null then
    raise exception 'Active staff account required';
  end if;

  select * into v_order
  from public.orders
  where id = p_order_id
  for update;

  if not found then
    raise exception 'Order not found';
  end if;

  if p_action = 'accept' then
    if v_role not in ('kitchen','manager') then raise exception 'Not allowed'; end if;
    if v_order.status <> 'new' then raise exception 'Order is not new'; end if;
    update public.orders set accepted_by=v_uid, accepted_at=now() where id=p_order_id returning * into v_order;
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
