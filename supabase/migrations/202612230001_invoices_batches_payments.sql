-- La Casa del Rif: table-session invoices, kitchen rounds, and split payments.
-- Additive migration: preserves existing orders and order_items.
-- REVIEW BEFORE RUNNING in Supabase SQL Editor. Do not run until the app flow is updated.

DO $$ BEGIN
  CREATE TYPE public.invoice_status AS ENUM ('open', 'closed');
EXCEPTION WHEN duplicate_object THEN NULL;
END $$;

DO $$ BEGIN
  CREATE TYPE public.order_batch_status AS ENUM ('new', 'preparing', 'ready', 'served', 'cancelled');
EXCEPTION WHEN duplicate_object THEN NULL;
END $$;

ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS invoice_status public.invoice_status NOT NULL DEFAULT 'open',
  ADD COLUMN IF NOT EXISTS closed_at timestamptz;

CREATE TABLE IF NOT EXISTS public.order_batches (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  batch_number integer NOT NULL CHECK (batch_number > 0),
  status public.order_batch_status NOT NULL DEFAULT 'new',
  created_by uuid NOT NULL REFERENCES public.staff_profiles(user_id),
  created_at timestamptz NOT NULL DEFAULT now(),
  accepted_by uuid REFERENCES public.staff_profiles(user_id),
  accepted_at timestamptz,
  prepared_by uuid REFERENCES public.staff_profiles(user_id),
  preparation_started_at timestamptz,
  completed_by uuid REFERENCES public.staff_profiles(user_id),
  ready_at timestamptz,
  served_by uuid REFERENCES public.staff_profiles(user_id),
  served_at timestamptz,
  UNIQUE (order_id, batch_number)
);

-- Preserve every existing item by assigning it to batch 1 for its current order.
INSERT INTO public.order_batches
  (order_id, batch_number, status, created_by, created_at,
   accepted_by, accepted_at, prepared_by, preparation_started_at,
   completed_by, ready_at, served_by, served_at)
SELECT
  o.id, 1,
  CASE o.status
    WHEN 'preparing' THEN 'preparing'::public.order_batch_status
    WHEN 'ready' THEN 'ready'::public.order_batch_status
    WHEN 'served' THEN 'served'::public.order_batch_status
    WHEN 'cancelled' THEN 'cancelled'::public.order_batch_status
    ELSE 'new'::public.order_batch_status
  END,
  o.created_by, o.created_at,
  o.accepted_by, o.accepted_at, o.prepared_by, o.preparation_started_at,
  o.completed_by, o.ready_at, o.served_by, o.served_at
FROM public.orders o
WHERE NOT EXISTS (
  SELECT 1 FROM public.order_batches b WHERE b.order_id = o.id
);

ALTER TABLE public.order_items
  ADD COLUMN IF NOT EXISTS batch_id uuid;

UPDATE public.order_items oi
SET batch_id = b.id
FROM public.order_batches b
WHERE b.order_id = oi.order_id
  AND oi.batch_id IS NULL;

ALTER TABLE public.order_items
  ALTER COLUMN batch_id SET NOT NULL;

DO $$ BEGIN
  ALTER TABLE public.order_items
    ADD CONSTRAINT order_items_batch_fk
    FOREIGN KEY (batch_id) REFERENCES public.order_batches(id) ON DELETE CASCADE;
EXCEPTION WHEN duplicate_object THEN NULL;
END $$;

CREATE INDEX IF NOT EXISTS order_batches_order_created_idx
  ON public.order_batches(order_id, batch_number);
CREATE INDEX IF NOT EXISTS order_items_batch_id_idx
  ON public.order_items(batch_id);

-- One open dine-in invoice per table. Takeaway orders remain independent invoices.
DO $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM public.orders
    WHERE order_type = 'dine_in'
      AND invoice_status = 'open'
    GROUP BY table_number
    HAVING COUNT(*) > 1
  ) THEN
    RAISE EXCEPTION
      'Cannot create one-open-invoice-per-table index: duplicate open dine-in orders exist. Review existing orders first.';
  END IF;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS orders_one_open_invoice_per_table_idx
  ON public.orders(table_number)
  WHERE order_type = 'dine_in' AND invoice_status = 'open';

CREATE TABLE IF NOT EXISTS public.order_payments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
  amount numeric(10,2) NOT NULL CHECK (amount > 0),
  payment_method text NOT NULL CHECK (payment_method IN ('cash', 'card')),
  created_by uuid NOT NULL REFERENCES public.staff_profiles(user_id),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS order_payments_order_created_idx
  ON public.order_payments(order_id, created_at);

ALTER TABLE public.order_batches ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_payments ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "staff read order batches" ON public.order_batches;
CREATE POLICY "staff read order batches"
ON public.order_batches FOR SELECT TO authenticated
USING ((SELECT public.current_staff_role()) IS NOT NULL);

DROP POLICY IF EXISTS "waiter or manager creates order batches" ON public.order_batches;
CREATE POLICY "waiter or manager creates order batches"
ON public.order_batches FOR INSERT TO authenticated
WITH CHECK (
  (SELECT public.current_staff_role()) IN ('waiter', 'manager')
  AND created_by = (SELECT auth.uid())
  AND EXISTS (
    SELECT 1 FROM public.orders o
    WHERE o.id = order_id AND o.invoice_status = 'open'
  )
);

DROP POLICY IF EXISTS "waiter or manager read order payments" ON public.order_payments;
CREATE POLICY "waiter or manager read order payments"
ON public.order_payments FOR SELECT TO authenticated
USING ((SELECT public.current_staff_role()) IN ('waiter', 'manager'));

-- Replace permissive item policies with rules tied to an open invoice and a new batch.
DROP POLICY IF EXISTS "waiter or manager adds order items" ON public.order_items;
CREATE POLICY "waiter or manager adds order items"
ON public.order_items FOR INSERT TO authenticated
WITH CHECK (
  (SELECT public.current_staff_role()) IN ('waiter', 'manager')
  AND EXISTS (
    SELECT 1
    FROM public.orders o
    JOIN public.order_batches b ON b.order_id = o.id
    WHERE o.id = order_id
      AND b.id = batch_id
      AND b.status = 'new'
      AND o.invoice_status = 'open'
  )
);

DROP POLICY IF EXISTS "waiter or manager updates order items" ON public.order_items;
CREATE POLICY "waiter or manager updates order items"
ON public.order_items FOR UPDATE TO authenticated
USING (
  (SELECT public.current_staff_role()) IN ('waiter', 'manager')
  AND EXISTS (
    SELECT 1
    FROM public.orders o
    JOIN public.order_batches b ON b.order_id = o.id
    WHERE o.id = order_id
      AND b.id = batch_id
      AND b.status = 'new'
      AND o.invoice_status = 'open'
  )
)
WITH CHECK (
  (SELECT public.current_staff_role()) IN ('waiter', 'manager')
  AND EXISTS (
    SELECT 1
    FROM public.orders o
    JOIN public.order_batches b ON b.order_id = o.id
    WHERE o.id = order_id
      AND b.id = batch_id
      AND b.status = 'new'
      AND o.invoice_status = 'open'
  )
);

DROP POLICY IF EXISTS "manager deletes order items" ON public.order_items;
CREATE POLICY "manager deletes order items"
ON public.order_items FOR DELETE TO authenticated
USING (
  (SELECT public.current_staff_role()) = 'manager'
  AND EXISTS (
    SELECT 1
    FROM public.orders o
    JOIN public.order_batches b ON b.order_id = o.id
    WHERE o.id = order_id
      AND b.id = batch_id
      AND b.status = 'new'
      AND o.invoice_status = 'open'
  )
);

-- No direct batch status writes or direct payment writes from client sessions.
GRANT SELECT ON public.order_batches TO authenticated;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON public.order_batches FROM anon, authenticated;
GRANT SELECT ON public.order_payments TO authenticated;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON public.order_payments FROM anon, authenticated;

-- RPC: open/reuse the current new batch for an open invoice.
CREATE OR REPLACE FUNCTION public.open_order_batch(p_order_id uuid)
RETURNS public.order_batches
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_role public.staff_role;
  v_order public.orders;
  v_batch public.order_batches;
  v_next integer;
BEGIN
  SELECT sp.role INTO v_role
  FROM public.staff_profiles sp
  WHERE sp.user_id = v_uid AND sp.active = true;

  IF v_role NOT IN ('waiter', 'manager') THEN
    RAISE EXCEPTION 'Active waiter or manager account required';
  END IF;

  SELECT * INTO v_order
  FROM public.orders
  WHERE id = p_order_id
  FOR UPDATE;

  IF NOT FOUND OR v_order.invoice_status <> 'open' THEN
    RAISE EXCEPTION 'Open invoice not found';
  END IF;

  SELECT * INTO v_batch
  FROM public.order_batches
  WHERE order_id = p_order_id AND status = 'new'
  ORDER BY batch_number DESC
  LIMIT 1
  FOR UPDATE;

  IF FOUND THEN
    RETURN v_batch;
  END IF;

  SELECT COALESCE(MAX(batch_number), 0) + 1 INTO v_next
  FROM public.order_batches
  WHERE order_id = p_order_id;

  INSERT INTO public.order_batches(order_id, batch_number, created_by)
  VALUES (p_order_id, v_next, v_uid)
  RETURNING * INTO v_batch;

  RETURN v_batch;
END;
$$;

REVOKE ALL ON FUNCTION public.open_order_batch(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.open_order_batch(uuid) TO authenticated;

-- RPC: kitchen advances a batch; waiter confirms service.
CREATE OR REPLACE FUNCTION public.transition_order_batch(p_batch_id uuid, p_action text)
RETURNS public.order_batches
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_role public.staff_role;
  v_batch public.order_batches;
BEGIN
  SELECT sp.role INTO v_role
  FROM public.staff_profiles sp
  WHERE sp.user_id = v_uid AND sp.active = true;

  IF v_role IS NULL THEN
    RAISE EXCEPTION 'Active staff account required';
  END IF;

  SELECT * INTO v_batch
  FROM public.order_batches
  WHERE id = p_batch_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Batch not found';
  END IF;

  IF p_action = 'start' THEN
    IF v_role NOT IN ('kitchen', 'manager') OR v_batch.status <> 'new' THEN
      RAISE EXCEPTION 'Not allowed or batch is not new';
    END IF;
    UPDATE public.order_batches
    SET status = 'preparing',
        accepted_by = COALESCE(accepted_by, v_uid),
        accepted_at = COALESCE(accepted_at, now()),
        prepared_by = v_uid,
        preparation_started_at = COALESCE(preparation_started_at, now())
    WHERE id = p_batch_id RETURNING * INTO v_batch;

  ELSIF p_action = 'ready' THEN
    IF v_role NOT IN ('kitchen', 'manager') OR v_batch.status <> 'preparing' THEN
      RAISE EXCEPTION 'Not allowed or batch is not preparing';
    END IF;
    UPDATE public.order_batches
    SET status = 'ready', completed_by = v_uid, ready_at = now()
    WHERE id = p_batch_id RETURNING * INTO v_batch;

  ELSIF p_action = 'served' THEN
    IF v_role NOT IN ('waiter', 'manager') OR v_batch.status <> 'ready' THEN
      RAISE EXCEPTION 'Not allowed or batch is not ready';
    END IF;
    UPDATE public.order_batches
    SET status = 'served', served_by = v_uid, served_at = now()
    WHERE id = p_batch_id RETURNING * INTO v_batch;

  ELSIF p_action = 'cancel' THEN
    IF v_role <> 'manager' OR v_batch.status IN ('served', 'cancelled') THEN
      RAISE EXCEPTION 'Manager only or batch cannot be cancelled';
    END IF;
    UPDATE public.order_batches
    SET status = 'cancelled'
    WHERE id = p_batch_id RETURNING * INTO v_batch;

  ELSE
    RAISE EXCEPTION 'Unknown action';
  END IF;

  INSERT INTO public.order_events(order_id, actor_id, event_type, details)
  VALUES (
    v_batch.order_id, v_uid, 'batch_' || p_action,
    jsonb_build_object('batch_id', v_batch.id, 'batch_number', v_batch.batch_number)
  );

  RETURN v_batch;
END;
$$;

REVOKE ALL ON FUNCTION public.transition_order_batch(uuid,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.transition_order_batch(uuid,text) TO authenticated;

-- RPC: record cash/card installments. Invoice closes automatically only when fully paid.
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

  IF v_role NOT IN ('waiter', 'manager') THEN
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

  IF v_paid + p_amount = v_total THEN
    UPDATE public.orders
    SET invoice_status = 'closed', closed_at = now()
    WHERE id = p_order_id;
  END IF;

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

-- Keep payments and batch data visible through Supabase Realtime.
DO $$ BEGIN
  ALTER PUBLICATION supabase_realtime ADD TABLE public.order_batches;
EXCEPTION WHEN duplicate_object THEN NULL;
END $$;
DO $$ BEGIN
  ALTER PUBLICATION supabase_realtime ADD TABLE public.order_payments;
EXCEPTION WHEN duplicate_object THEN NULL;
END $$;

-- IMPORTANT:
-- 1) The application must call open_order_batch(order_id) before inserting a new round's items.
-- 2) Insert each item with the returned batch_id.
-- 3) Use transition_order_batch(batch_id, 'start'|'ready'|'served') for kitchen/service status.
-- 4) Use record_invoice_payment(order_id, amount, 'cash'|'card') for each installment.
-- 5) Do not use the legacy transition_order RPC for the new batch workflow.
