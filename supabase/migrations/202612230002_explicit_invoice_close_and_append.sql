-- La Casa del Rif: explicit invoice closing and atomic append-to-table-invoice.
-- Additive and non-destructive. Run after the existing invoice/batch migrations.

CREATE OR REPLACE FUNCTION public.record_invoice_payment(
  p_order_id uuid,
  p_amount numeric,
  p_method text
)
RETURNS public.order_payments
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
  v_payment public.order_payments;
BEGIN
  SELECT sp.role INTO v_role
  FROM public.staff_profiles sp
  WHERE sp.user_id = v_uid AND sp.active = true;

  IF v_role IS NULL OR v_role NOT IN ('waiter', 'manager') THEN
    RAISE EXCEPTION 'Active waiter or manager account required';
  END IF;

  IF p_amount IS NULL OR p_amount <= 0 OR p_method NOT IN ('cash', 'card') THEN
    RAISE EXCEPTION 'Invalid payment amount or method';
  END IF;

  SELECT * INTO v_order
  FROM public.orders
  WHERE id = p_order_id
  FOR UPDATE;

  IF NOT FOUND OR v_order.invoice_status <> 'open' THEN
    RAISE EXCEPTION 'Open invoice not found';
  END IF;

  SELECT COALESCE(SUM(quantity * unit_price), 0)::numeric(12,2)
  INTO v_total
  FROM public.order_items
  WHERE order_id = p_order_id;

  SELECT COALESCE(SUM(amount), 0)::numeric(12,2)
  INTO v_paid
  FROM public.order_payments
  WHERE order_id = p_order_id;

  IF p_amount > v_total - v_paid THEN
    RAISE EXCEPTION 'Payment exceeds remaining balance';
  END IF;

  INSERT INTO public.order_payments(order_id, amount, payment_method, created_by)
  VALUES (p_order_id, p_amount, p_method, v_uid)
  RETURNING * INTO v_payment;

  -- Deliberately do NOT close the invoice here. Closing is a separate action.

  INSERT INTO public.order_events(order_id, actor_id, event_type, details)
  VALUES (
    p_order_id, v_uid, 'payment_recorded',
    jsonb_build_object('payment_id', v_payment.id, 'amount', v_payment.amount,
                       'method', v_payment.payment_method)
  );

  RETURN v_payment;
END;
$$;

REVOKE ALL ON FUNCTION public.record_invoice_payment(uuid,numeric,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.record_invoice_payment(uuid,numeric,text) TO authenticated;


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
    SELECT 1 FROM public.order_batches b WHERE b.order_id = p_order_id
  ) OR EXISTS (
    SELECT 1
    FROM public.order_batches b
    WHERE b.order_id = p_order_id
      AND b.status NOT IN ('served', 'cancelled')
  ) THEN
    RAISE EXCEPTION 'All batches must be served or cancelled before closing';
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


CREATE OR REPLACE FUNCTION public.append_items_to_open_invoice(
  p_order_type public.order_type,
  p_table_number integer,
  p_items jsonb,
  p_notes text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_role public.staff_role;
  v_order public.orders;
  v_batch public.order_batches;
  v_order_id uuid;
  v_item jsonb;
  v_name text;
  v_qty integer;
  v_price numeric(10,2);
BEGIN
  SELECT sp.role INTO v_role
  FROM public.staff_profiles sp
  WHERE sp.user_id = v_uid AND sp.active = true;

  IF v_role IS NULL OR v_role NOT IN ('waiter', 'manager') THEN
    RAISE EXCEPTION 'Active waiter or manager account required';
  END IF;

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array'
     OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'Add at least one item';
  END IF;

  IF p_order_type = 'takeaway' THEN
    v_order_id := public.create_staff_order(p_order_type, NULL, p_items, p_notes);
    SELECT * INTO v_order FROM public.orders WHERE id = v_order_id;
    SELECT * INTO v_batch
    FROM public.order_batches
    WHERE order_id = v_order_id
    ORDER BY batch_number
    LIMIT 1;
    RETURN jsonb_build_object(
      'order_id', v_order.id, 'order_number', v_order.order_number,
      'batch_id', v_batch.id, 'batch_number', v_batch.batch_number,
      'created_invoice', true
    );
  ELSIF p_order_type <> 'dine_in' OR p_table_number IS NULL THEN
    RAISE EXCEPTION 'Valid order type and table number are required';
  END IF;

  -- Serialize all invoice creation/append operations for this table.
  PERFORM 1
  FROM public.restaurant_tables t
  WHERE t.table_number = p_table_number AND t.active = true
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Table is not active or does not exist';
  END IF;

  SELECT * INTO v_order
  FROM public.orders o
  WHERE o.order_type = 'dine_in'
    AND o.table_number = p_table_number
    AND o.invoice_status = 'open'
  FOR UPDATE;

  IF NOT FOUND THEN
    -- Table row is locked, so another call for this table cannot race this insert.
    v_order_id := public.create_staff_order(p_order_type, p_table_number, p_items, p_notes);
    SELECT * INTO v_order FROM public.orders WHERE id = v_order_id;
    SELECT * INTO v_batch
    FROM public.order_batches
    WHERE order_id = v_order_id
    ORDER BY batch_number
    LIMIT 1;
    RETURN jsonb_build_object(
      'order_id', v_order.id, 'order_number', v_order.order_number,
      'batch_id', v_batch.id, 'batch_number', v_batch.batch_number,
      'created_invoice', true
    );
  END IF;

  v_batch := public.open_order_batch(v_order.id);

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
  LOOP
    v_name := nullif(btrim(v_item->>'item_name'), '');
    v_qty := (v_item->>'quantity')::integer;
    v_price := (v_item->>'unit_price')::numeric;

    IF v_name IS NULL OR v_qty IS NULL OR v_qty < 1
       OR v_price IS NULL OR v_price < 0 THEN
      RAISE EXCEPTION 'Invalid item name, quantity, or price';
    END IF;

    INSERT INTO public.order_items(order_id, batch_id, item_name, quantity, unit_price, notes)
    VALUES (
      v_order.id, v_batch.id, v_name, v_qty, v_price,
      nullif(v_item->>'notes', '')
    );
  END LOOP;

  INSERT INTO public.order_events(order_id, actor_id, event_type, details)
  VALUES (
    v_order.id, v_uid, 'items_added_to_invoice',
    jsonb_build_object('batch_id', v_batch.id, 'batch_number', v_batch.batch_number)
  );

  RETURN jsonb_build_object(
    'order_id', v_order.id, 'order_number', v_order.order_number,
    'batch_id', v_batch.id, 'batch_number', v_batch.batch_number,
    'created_invoice', false
  );
END;
$$;

REVOKE ALL ON FUNCTION public.append_items_to_open_invoice(public.order_type,integer,jsonb,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.append_items_to_open_invoice(public.order_type,integer,jsonb,text) TO authenticated;
