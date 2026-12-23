-- La Casa del Rif: independent kitchen/service status per menu item.
-- Additive migration. Existing orders and items are preserved.
-- Run after 202612230002_explicit_invoice_close_and_append.sql.

ALTER TABLE public.order_items
  ADD COLUMN IF NOT EXISTS status public.order_batch_status NOT NULL DEFAULT 'new',
  ADD COLUMN IF NOT EXISTS prepared_by uuid REFERENCES public.staff_profiles(user_id),
  ADD COLUMN IF NOT EXISTS preparation_started_at timestamptz,
  ADD COLUMN IF NOT EXISTS completed_by uuid REFERENCES public.staff_profiles(user_id),
  ADD COLUMN IF NOT EXISTS ready_at timestamptz,
  ADD COLUMN IF NOT EXISTS served_by uuid REFERENCES public.staff_profiles(user_id),
  ADD COLUMN IF NOT EXISTS served_at timestamptz;

-- Migrate the current batch state onto each existing item without deleting history.
UPDATE public.order_items oi
SET status = b.status,
    prepared_by = b.prepared_by,
    preparation_started_at = b.preparation_started_at,
    completed_by = b.completed_by,
    ready_at = b.ready_at,
    served_by = b.served_by,
    served_at = b.served_at
FROM public.order_batches b
WHERE b.id = oi.batch_id;

CREATE INDEX IF NOT EXISTS order_items_order_status_idx
  ON public.order_items(order_id, status);

-- Kitchen changes one item at a time; the waiter serves one ready item at a time.
CREATE OR REPLACE FUNCTION public.transition_order_item(
  p_item_id uuid,
  p_action text
)
RETURNS public.order_items
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_role public.staff_role;
  v_item public.order_items;
  v_order public.orders;
BEGIN
  SELECT sp.role INTO v_role
  FROM public.staff_profiles sp
  WHERE sp.user_id = v_uid AND sp.active = true;

  IF v_role IS NULL THEN
    RAISE EXCEPTION 'Active staff account required';
  END IF;

  SELECT * INTO v_item
  FROM public.order_items
  WHERE id = p_item_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Order item not found';
  END IF;

  SELECT * INTO v_order
  FROM public.orders
  WHERE id = v_item.order_id
  FOR UPDATE;

  IF NOT FOUND OR v_order.invoice_status <> 'open' THEN
    RAISE EXCEPTION 'Open invoice not found';
  END IF;

  IF p_action = 'start' THEN
    IF v_role NOT IN ('kitchen', 'manager') OR v_item.status <> 'new' THEN
      RAISE EXCEPTION 'Not allowed or item is not new';
    END IF;
    UPDATE public.order_items
    SET status = 'preparing',
        prepared_by = v_uid,
        preparation_started_at = now()
    WHERE id = p_item_id RETURNING * INTO v_item;

  ELSIF p_action = 'ready' THEN
    IF v_role NOT IN ('kitchen', 'manager') OR v_item.status <> 'preparing' THEN
      RAISE EXCEPTION 'Not allowed or item is not being prepared';
    END IF;
    UPDATE public.order_items
    SET status = 'ready', completed_by = v_uid, ready_at = now()
    WHERE id = p_item_id RETURNING * INTO v_item;

  ELSIF p_action = 'served' THEN
    IF v_role NOT IN ('waiter', 'manager') OR v_item.status <> 'ready' THEN
      RAISE EXCEPTION 'Not allowed or item is not ready';
    END IF;
    UPDATE public.order_items
    SET status = 'served', served_by = v_uid, served_at = now()
    WHERE id = p_item_id RETURNING * INTO v_item;

  ELSIF p_action = 'cancel' THEN
    IF v_role <> 'manager' OR v_item.status IN ('served', 'cancelled') THEN
      RAISE EXCEPTION 'Manager only or item cannot be cancelled';
    END IF;
    UPDATE public.order_items
    SET status = 'cancelled'
    WHERE id = p_item_id RETURNING * INTO v_item;

  ELSE
    RAISE EXCEPTION 'Unknown action';
  END IF;

  INSERT INTO public.order_events(order_id, actor_id, event_type, details)
  VALUES (
    v_item.order_id, v_uid, 'item_' || p_action,
    jsonb_build_object('item_id', v_item.id, 'item_name', v_item.item_name,
                       'item_status', v_item.status)
  );

  RETURN v_item;
END;
$$;

REVOKE ALL ON FUNCTION public.transition_order_item(uuid,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.transition_order_item(uuid,text) TO authenticated;

-- Closing requires every individual item to have been served or cancelled.
CREATE OR REPLACE FUNCTION public.close_invoice(p_order_id uuid)
RETURNS public.orders
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_role public.staff_role;
  v_order public.orders;
  v_total numeric(12,2);
  v_paid numeric(12,2);
BEGIN
  SELECT sp.role INTO v_role
  FROM public.staff_profiles sp
  WHERE sp.user_id = v_uid AND sp.active = true;

  IF v_role IS NULL OR v_role NOT IN ('waiter', 'manager') THEN
    RAISE EXCEPTION 'Active waiter or manager account required';
  END IF;

  SELECT * INTO v_order
  FROM public.orders
  WHERE id = p_order_id
  FOR UPDATE;

  IF NOT FOUND OR v_order.invoice_status <> 'open' THEN
    RAISE EXCEPTION 'Open invoice not found';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.order_items oi WHERE oi.order_id = p_order_id
  ) OR EXISTS (
    SELECT 1 FROM public.order_items oi
    WHERE oi.order_id = p_order_id
      AND oi.status NOT IN ('served', 'cancelled')
  ) THEN
    RAISE EXCEPTION 'All individual items must be served or cancelled before closing';
  END IF;

  SELECT COALESCE(SUM(quantity * unit_price), 0)::numeric(12,2)
  INTO v_total
  FROM public.order_items
  WHERE order_id = p_order_id;

  SELECT COALESCE(SUM(amount), 0)::numeric(12,2)
  INTO v_paid
  FROM public.order_payments
  WHERE order_id = p_order_id;

  IF v_total <= 0 OR v_paid <> v_total THEN
    RAISE EXCEPTION 'Invoice must be fully paid before closing (total %, paid %)', v_total, v_paid;
  END IF;

  UPDATE public.orders
  SET invoice_status = 'closed', closed_at = now()
  WHERE id = p_order_id
  RETURNING * INTO v_order;

  INSERT INTO public.order_events(order_id, actor_id, event_type, details)
  VALUES (p_order_id, v_uid, 'invoice_closed',
          jsonb_build_object('total', v_total, 'paid', v_paid));

  RETURN v_order;
END;
$$;

REVOKE ALL ON FUNCTION public.close_invoice(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.close_invoice(uuid) TO authenticated;

-- Keep item-level status changes live on kitchen and waiter screens.
DO $$
BEGIN
  ALTER PUBLICATION supabase_realtime ADD TABLE public.order_items;
EXCEPTION WHEN duplicate_object THEN NULL;
END $$;
