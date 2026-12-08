ALTER TABLE public.invoices ADD COLUMN IF NOT EXISTS prices_include_tax boolean NOT NULL DEFAULT false;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS idempotency_key uuid;
ALTER TABLE public.receipts ADD COLUMN IF NOT EXISTS idempotency_key uuid;
CREATE UNIQUE INDEX IF NOT EXISTS payments_idempotency_key_key ON public.payments(idempotency_key) WHERE idempotency_key IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS receipts_idempotency_key_key ON public.receipts(idempotency_key) WHERE idempotency_key IS NOT NULL;
ALTER TABLE public.taxes ADD COLUMN IF NOT EXISTS liability_account_id uuid REFERENCES public.chart_of_accounts(id);

INSERT INTO public.chart_of_accounts (code, name, account_type, account_subtype, is_system, opening_balance, current_balance, currency)
SELECT v.code, v.name, v.t::account_type, v.st::account_subtype, true, 0, 0, 'GHS'
FROM (VALUES
  ('1020','Card Settlement Clearing','asset','current_asset'),
  ('1030','Mobile Money Clearing','asset','current_asset'),
  ('1040','Undeposited Cheques','asset','current_asset'),
  ('6900','Payment Processing Fees','expense','operating_expense')) AS v(code,name,t,st)
WHERE NOT EXISTS (SELECT 1 FROM public.chart_of_accounts c WHERE c.code = v.code);

CREATE TABLE public.journal_entries (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  entry_number text NOT NULL UNIQUE,
  entry_date date NOT NULL DEFAULT current_date,
  description text NOT NULL,
  source_type text NOT NULL,
  source_id uuid,
  currency text NOT NULL DEFAULT 'GHS',
  created_by uuid,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.journal_lines (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  entry_id uuid NOT NULL REFERENCES public.journal_entries(id) ON DELETE CASCADE,
  account_id uuid NOT NULL REFERENCES public.chart_of_accounts(id),
  debit numeric(15,2) NOT NULL DEFAULT 0 CHECK (debit >= 0),
  credit numeric(15,2) NOT NULL DEFAULT 0 CHECK (credit >= 0),
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX journal_lines_entry_id_idx ON public.journal_lines(entry_id);
CREATE INDEX journal_lines_account_id_idx ON public.journal_lines(account_id);
CREATE INDEX journal_entries_date_idx ON public.journal_entries(entry_date);
CREATE INDEX journal_entries_source_idx ON public.journal_entries(source_type, source_id);

CREATE TABLE public.payment_clearing_settlements (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  clearing_account_id uuid NOT NULL REFERENCES public.chart_of_accounts(id),
  gross_amount numeric(15,2) NOT NULL CHECK (gross_amount > 0),
  fee_amount numeric(15,2) NOT NULL DEFAULT 0 CHECK (fee_amount >= 0),
  net_amount numeric(15,2) NOT NULL,
  settled_on date NOT NULL,
  provider_reference text NOT NULL,
  bank_reference text NOT NULL,
  notes text,
  idempotency_key uuid NOT NULL UNIQUE,
  journal_entry_id uuid REFERENCES public.journal_entries(id),
  created_by uuid,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX pcs_account_idx ON public.payment_clearing_settlements(clearing_account_id);
CREATE INDEX pcs_journal_idx ON public.payment_clearing_settlements(journal_entry_id);

GRANT SELECT ON public.journal_entries, public.journal_lines, public.payment_clearing_settlements TO authenticated;
GRANT ALL ON public.journal_entries, public.journal_lines, public.payment_clearing_settlements TO service_role;
ALTER TABLE public.journal_entries ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.journal_lines ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payment_clearing_settlements ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Finance staff read journal entries" ON public.journal_entries FOR SELECT TO authenticated
  USING (public.has_any_role(ARRAY['admin','accountant','auditor']));
CREATE POLICY "Finance staff read journal lines" ON public.journal_lines FOR SELECT TO authenticated
  USING (public.has_any_role(ARRAY['admin','accountant','auditor']));
CREATE POLICY "Finance staff read settlements" ON public.payment_clearing_settlements FOR SELECT TO authenticated
  USING (public.has_any_role(ARRAY['admin','accountant','auditor']));

INSERT INTO public.sequences (name, prefix, current_value, padding)
SELECT 'journal','JE-',0,6 WHERE NOT EXISTS (SELECT 1 FROM public.sequences WHERE name='journal');
INSERT INTO public.sequences (name, prefix, current_value, padding)
SELECT 'payment','PAY-',0,6 WHERE NOT EXISTS (SELECT 1 FROM public.sequences WHERE name='payment');
INSERT INTO public.sequences (name, prefix, current_value, padding)
SELECT 'receipt','RCP-',0,6 WHERE NOT EXISTS (SELECT 1 FROM public.sequences WHERE name='receipt');
INSERT INTO public.sequences (name, prefix, current_value, padding)
SELECT 'invoice','INV-',0,6 WHERE NOT EXISTS (SELECT 1 FROM public.sequences WHERE name='invoice');

-- Internal helpers (not callable by app users)
CREATE OR REPLACE FUNCTION public._acct(_code text) RETURNS uuid LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE v uuid;
BEGIN
  SELECT id INTO v FROM public.chart_of_accounts WHERE code = _code;
  IF v IS NULL THEN RAISE EXCEPTION 'Account % is missing from the chart of accounts', _code; END IF;
  RETURN v;
END $$;

CREATE OR REPLACE FUNCTION public._method_account(_m payment_method) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE _m WHEN 'cash' THEN '1000' WHEN 'bank_transfer' THEN '1010'
    WHEN 'credit_card' THEN '1020' WHEN 'debit_card' THEN '1020'
    WHEN 'mobile_payment' THEN '1030' WHEN 'check' THEN '1040' ELSE '1000' END
$$;

CREATE OR REPLACE FUNCTION public._post_journal(_date date, _desc text, _src text, _src_id uuid, _lines jsonb)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_id uuid; v_num text; v_dr numeric; v_cr numeric; v_cur text;
BEGIN
  SELECT COALESCE(sum((l->>'debit')::numeric),0), COALESCE(sum((l->>'credit')::numeric),0)
    INTO v_dr, v_cr FROM jsonb_array_elements(_lines) l;
  IF round(v_dr,2) <> round(v_cr,2) OR v_dr = 0 THEN
    RAISE EXCEPTION 'Journal entry is not balanced (debits %, credits %)', v_dr, v_cr;
  END IF;
  UPDATE public.sequences SET current_value = current_value + 1, updated_at = now()
    WHERE name = 'journal' RETURNING prefix || lpad(current_value::text, padding, '0') INTO v_num;
  SELECT COALESCE(currency_code,'GHS') INTO v_cur FROM public.company_settings LIMIT 1;
  INSERT INTO public.journal_entries (entry_number, entry_date, description, source_type, source_id, currency, created_by)
    VALUES (v_num, _date, _desc, _src, _src_id, COALESCE(v_cur,'GHS'), auth.uid()) RETURNING id INTO v_id;
  INSERT INTO public.journal_lines (entry_id, account_id, debit, credit)
    SELECT v_id, public._acct(l->>'code'), round(COALESCE((l->>'debit')::numeric,0),2), round(COALESCE((l->>'credit')::numeric,0),2)
    FROM jsonb_array_elements(_lines) l
    WHERE COALESCE((l->>'debit')::numeric,0) > 0 OR COALESCE((l->>'credit')::numeric,0) > 0;
  RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION public._require_roles(_roles text[]) RETURNS void LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501'; END IF;
  IF NOT public.has_any_role(_roles) THEN RAISE EXCEPTION 'You do not have permission for this action' USING ERRCODE = '42501'; END IF;
END $$;

CREATE OR REPLACE FUNCTION public._next_number(_seq text) RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v text;
BEGIN
  UPDATE public.sequences SET current_value = current_value + 1, updated_at = now()
    WHERE name = _seq RETURNING prefix || lpad(current_value::text, padding, '0') INTO v;
  IF v IS NULL THEN RAISE EXCEPTION 'Sequence % not found', _seq; END IF;
  RETURN v;
END $$;

-- Kept for screens that ask for the active business; this app runs as a single business.
CREATE OR REPLACE FUNCTION public.current_business_id() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT NULL::uuid $$;

CREATE OR REPLACE FUNCTION public.create_invoice_draft(
  p_customer_id uuid, p_issue_date date, p_due_date date, p_notes text, p_terms text,
  p_prices_include_tax boolean, p_subtotal numeric, p_discount_amount numeric, p_tax_amount numeric,
  p_total_amount numeric, p_items jsonb)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_id uuid; v_item jsonb; v_sum numeric := 0;
BEGIN
  PERFORM public._require_roles(ARRAY['admin','accountant','cashier']);
  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN RAISE EXCEPTION 'An invoice needs at least one line item'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.customers WHERE id = p_customer_id AND deleted_at IS NULL) THEN RAISE EXCEPTION 'Customer not found'; END IF;
  SELECT COALESCE(sum((i->>'line_total')::numeric),0) INTO v_sum FROM jsonb_array_elements(p_items) i;
  IF p_total_amount < 0 OR abs(round(p_subtotal - p_discount_amount + CASE WHEN p_prices_include_tax THEN 0 ELSE p_tax_amount END, 2) - round(p_total_amount,2)) > 0.01 THEN
    RAISE EXCEPTION 'Invoice totals do not reconcile';
  END IF;
  INSERT INTO public.invoices (invoice_number, customer_id, status, issue_date, due_date, subtotal, discount_amount, tax_amount,
    total_amount, amount_paid, balance_due, notes, terms, prices_include_tax, created_by)
  VALUES (public._next_number('invoice'), p_customer_id, 'draft', COALESCE(p_issue_date, current_date), p_due_date,
    round(p_subtotal,2), round(p_discount_amount,2), round(p_tax_amount,2), round(p_total_amount,2), 0, round(p_total_amount,2),
    p_notes, p_terms, COALESCE(p_prices_include_tax,false), auth.uid())
  RETURNING id INTO v_id;
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    INSERT INTO public.invoice_items (invoice_id, product_id, description, quantity, unit_price, discount_type, discount_value,
      tax_rate, tax_amount, line_total, sort_order)
    VALUES (v_id, NULLIF(v_item->>'product_id','')::uuid, v_item->>'description', (v_item->>'quantity')::numeric,
      (v_item->>'unit_price')::numeric, NULLIF(v_item->>'discount_type','')::discount_type, COALESCE((v_item->>'discount_value')::numeric,0),
      COALESCE((v_item->>'tax_rate')::numeric,0), COALESCE((v_item->>'tax_amount')::numeric,0), (v_item->>'line_total')::numeric,
      COALESCE((v_item->>'sort_order')::int,0));
  END LOOP;
  INSERT INTO public.invoice_taxes (invoice_id, tax_id, taxable_amount, tax_rate, tax_amount)
  SELECT v_id, t.id, round(sum((tb->>'taxable_amount')::numeric),2), t.rate, round(sum((tb->>'tax_amount')::numeric),2)
  FROM jsonb_array_elements(p_items) i, jsonb_array_elements(COALESCE(i->'tax_breakdown','[]'::jsonb)) tb
  JOIN public.taxes t ON t.id = (tb->>'tax_id')::uuid
  GROUP BY t.id, t.rate;
  RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION public.issue_invoice(p_invoice_id uuid) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v public.invoices%ROWTYPE;
BEGIN
  PERFORM public._require_roles(ARRAY['admin','accountant','cashier']);
  SELECT * INTO v FROM public.invoices WHERE id = p_invoice_id AND deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Invoice not found'; END IF;
  IF v.status <> 'draft' THEN RAISE EXCEPTION 'Only draft invoices can be issued'; END IF;
  UPDATE public.invoices SET status = 'issued', issued_at = now(), issued_by = auth.uid(), is_locked = true,
    balance_due = total_amount - COALESCE(amount_paid,0) WHERE id = p_invoice_id;
  IF COALESCE(v.total_amount,0) > 0 THEN
    PERFORM public._post_journal(COALESCE(v.issue_date, current_date), 'Invoice ' || v.invoice_number, 'invoice', v.id,
      jsonb_build_array(
        jsonb_build_object('code','1100','debit',v.total_amount),
        jsonb_build_object('code','4000','credit',v.total_amount - COALESCE(v.tax_amount,0)),
        jsonb_build_object('code','2100','credit',COALESCE(v.tax_amount,0))));
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.record_invoice_payment(
  p_invoice_id uuid, p_customer_id uuid, p_amount numeric, p_payment_method payment_method,
  p_reference_number text, p_notes text, p_idempotency_key uuid)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_inv public.invoices%ROWTYPE; v_id uuid; v_num text; v_paid numeric; v_bal numeric;
BEGIN
  PERFORM public._require_roles(ARRAY['admin','accountant','cashier']);
  IF p_idempotency_key IS NOT NULL THEN
    SELECT id INTO v_id FROM public.payments WHERE idempotency_key = p_idempotency_key;
    IF v_id IS NOT NULL THEN RETURN v_id; END IF;
  END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN RAISE EXCEPTION 'Payment amount must be greater than zero'; END IF;
  SELECT * INTO v_inv FROM public.invoices WHERE id = p_invoice_id AND deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Invoice not found'; END IF;
  IF v_inv.customer_id <> p_customer_id THEN RAISE EXCEPTION 'Payment customer does not match the invoice'; END IF;
  IF v_inv.status IN ('draft','canceled') THEN RAISE EXCEPTION 'Payments can only be recorded on issued invoices'; END IF;
  v_bal := COALESCE(v_inv.total_amount,0) - COALESCE(v_inv.amount_paid,0);
  IF round(p_amount,2) > round(v_bal,2) THEN RAISE EXCEPTION 'Payment exceeds the balance due (%)', round(v_bal,2); END IF;
  v_num := public._next_number('payment');
  INSERT INTO public.payments (payment_number, invoice_id, customer_id, amount, payment_method, payment_date, reference_number, notes, processed_by, idempotency_key)
  VALUES (v_num, p_invoice_id, p_customer_id, round(p_amount,2), p_payment_method, now(), p_reference_number, p_notes, auth.uid(), p_idempotency_key)
  RETURNING id INTO v_id;
  v_paid := COALESCE(v_inv.amount_paid,0) + round(p_amount,2);
  UPDATE public.invoices SET amount_paid = v_paid, balance_due = total_amount - v_paid,
    status = CASE WHEN total_amount - v_paid <= 0 THEN 'paid'::invoice_status ELSE 'partially_paid'::invoice_status END
  WHERE id = p_invoice_id;
  PERFORM public._post_journal(current_date, 'Payment ' || v_num || ' for ' || v_inv.invoice_number, 'payment', v_id,
    jsonb_build_array(jsonb_build_object('code', public._method_account(p_payment_method), 'debit', p_amount),
                      jsonb_build_object('code','1100','credit', p_amount)));
  RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION public.create_receipt_with_payment(
  p_customer_id uuid, p_invoice_id uuid, p_payment_id uuid, p_amount numeric, p_payment_method payment_method,
  p_idempotency_key uuid, p_notes text, p_signature_data text, p_reference_number text,
  p_signature_hash text, p_checksum text, p_issuer_name text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_id uuid; v_payment uuid := p_payment_id; v_pay public.payments%ROWTYPE; v_num text;
BEGIN
  PERFORM public._require_roles(ARRAY['admin','accountant','cashier']);
  IF p_idempotency_key IS NOT NULL THEN
    SELECT id INTO v_id FROM public.receipts WHERE idempotency_key = p_idempotency_key;
    IF v_id IS NOT NULL THEN RETURN v_id; END IF;
  END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN RAISE EXCEPTION 'Receipt amount must be greater than zero'; END IF;
  IF v_payment IS NOT NULL THEN
    SELECT * INTO v_pay FROM public.payments WHERE id = v_payment AND deleted_at IS NULL;
    IF NOT FOUND THEN RAISE EXCEPTION 'Payment not found'; END IF;
    IF v_pay.customer_id <> p_customer_id THEN RAISE EXCEPTION 'Receipt customer does not match the payment'; END IF;
  ELSIF p_invoice_id IS NOT NULL THEN
    v_payment := public.record_invoice_payment(p_invoice_id, p_customer_id, p_amount, p_payment_method, p_reference_number, p_notes, p_idempotency_key);
  END IF;
  v_num := public._next_number('receipt');
  INSERT INTO public.receipts (receipt_number, invoice_id, payment_id, customer_id, amount, payment_method, status, issue_date,
    notes, issued_by, issuer_name, signature_data, signature_hash, checksum, is_locked, idempotency_key)
  VALUES (v_num, COALESCE(p_invoice_id, v_pay.invoice_id), v_payment, p_customer_id, round(p_amount,2), p_payment_method, 'issued', now(),
    p_notes, auth.uid(), COALESCE(p_issuer_name,'Unknown'), p_signature_data, p_signature_hash, p_checksum, true, p_idempotency_key)
  RETURNING id INTO v_id;
  IF v_payment IS NULL THEN
    PERFORM public._post_journal(current_date, 'Receipt ' || v_num, 'receipt', v_id,
      jsonb_build_array(jsonb_build_object('code', public._method_account(p_payment_method), 'debit', p_amount),
                        jsonb_build_object('code','4000','credit', p_amount)));
  END IF;
  RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION public.void_receipt_and_reconcile(receipt_id uuid) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_r public.receipts%ROWTYPE; v_p public.payments%ROWTYPE;
BEGIN
  PERFORM public._require_roles(ARRAY['admin']);
  SELECT * INTO v_r FROM public.receipts r WHERE r.id = void_receipt_and_reconcile.receipt_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Receipt not found'; END IF;
  IF v_r.status = 'void' THEN RETURN; END IF;
  UPDATE public.receipts SET status = 'void' WHERE id = v_r.id;
  IF v_r.payment_id IS NOT NULL THEN
    SELECT * INTO v_p FROM public.payments WHERE id = v_r.payment_id FOR UPDATE;
    -- Only reverse a payment this receipt created; receipts for earlier payments are copies.
    IF FOUND AND v_p.deleted_at IS NULL AND v_r.idempotency_key IS NOT NULL AND v_p.idempotency_key = v_r.idempotency_key THEN
      UPDATE public.payments SET deleted_at = now() WHERE id = v_p.id;
      UPDATE public.invoices SET amount_paid = GREATEST(COALESCE(amount_paid,0) - v_p.amount, 0),
        balance_due = total_amount - GREATEST(COALESCE(amount_paid,0) - v_p.amount, 0),
        status = CASE WHEN GREATEST(COALESCE(amount_paid,0) - v_p.amount, 0) = 0 THEN 'issued'::invoice_status ELSE 'partially_paid'::invoice_status END
      WHERE id = v_p.invoice_id;
      PERFORM public._post_journal(current_date, 'Reversal of payment ' || v_p.payment_number || ' (receipt ' || v_r.receipt_number || ' voided)', 'payment_reversal', v_p.id,
        jsonb_build_array(jsonb_build_object('code','1100','debit', v_p.amount),
                          jsonb_build_object('code', public._method_account(v_p.payment_method), 'credit', v_p.amount)));
    END IF;
  ELSE
    PERFORM public._post_journal(current_date, 'Reversal of receipt ' || v_r.receipt_number, 'receipt_reversal', v_r.id,
      jsonb_build_array(jsonb_build_object('code','4000','debit', v_r.amount),
                        jsonb_build_object('code', public._method_account(v_r.payment_method), 'credit', v_r.amount)));
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.get_customer_account_balances(p_as_of_date date, p_customer_id uuid DEFAULT NULL)
RETURNS TABLE(customer_id uuid, customer_code text, customer_name text, invoiced_amount numeric, payments_received numeric,
  credit_notes_applied numeric, customer_credits_applied numeric, outstanding_balance numeric, as_of_date date)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  PERFORM public._require_roles(ARRAY['admin','accountant','cashier','auditor']);
  RETURN QUERY
  SELECT c.id, c.code, c.name, COALESCE(i.amt,0), COALESCE(p.amt,0), 0::numeric, 0::numeric,
         COALESCE(i.amt,0) - COALESCE(p.amt,0), p_as_of_date
  FROM public.customers c
  LEFT JOIN (SELECT inv.customer_id cid, sum(inv.total_amount) amt FROM public.invoices inv
             WHERE inv.deleted_at IS NULL AND inv.status NOT IN ('draft','canceled') AND COALESCE(inv.issue_date, inv.created_at::date) <= p_as_of_date
             GROUP BY 1) i ON i.cid = c.id
  LEFT JOIN (SELECT pay.customer_id cid, sum(pay.amount) amt FROM public.payments pay
             WHERE pay.deleted_at IS NULL AND pay.payment_date::date <= p_as_of_date GROUP BY 1) p ON p.cid = c.id
  WHERE c.deleted_at IS NULL AND (p_customer_id IS NULL OR c.id = p_customer_id)
  ORDER BY c.name;
END $$;

CREATE OR REPLACE FUNCTION public.get_payment_clearing_balances()
RETURNS TABLE(account_code text, account_name text, clearing_balance numeric)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  PERFORM public._require_roles(ARRAY['admin','accountant','auditor']);
  RETURN QUERY
  SELECT a.code, a.name, COALESCE(sum(l.debit - l.credit),0)::numeric
  FROM public.chart_of_accounts a LEFT JOIN public.journal_lines l ON l.account_id = a.id
  WHERE a.code IN ('1020','1030','1040') GROUP BY a.code, a.name ORDER BY a.code;
END $$;

CREATE OR REPLACE FUNCTION public.get_payment_clearing_settlements()
RETURNS TABLE(settlement_id uuid, settled_on date, account_code text, account_name text, provider_reference text,
  bank_reference text, gross_amount numeric, fee_amount numeric, net_amount numeric)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  PERFORM public._require_roles(ARRAY['admin','accountant','auditor']);
  RETURN QUERY
  SELECT s.id, s.settled_on, a.code, a.name, s.provider_reference, s.bank_reference, s.gross_amount, s.fee_amount, s.net_amount
  FROM public.payment_clearing_settlements s JOIN public.chart_of_accounts a ON a.id = s.clearing_account_id
  ORDER BY s.settled_on DESC, s.created_at DESC LIMIT 200;
END $$;

CREATE OR REPLACE FUNCTION public.settle_payment_clearing_account(
  p_clearing_account_code text, p_gross_amount numeric, p_fee_amount numeric, p_settled_on date,
  p_provider_reference text, p_bank_reference text, p_idempotency_key uuid, p_notes text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_id uuid; v_bal numeric; v_je uuid; v_acct uuid;
BEGIN
  PERFORM public._require_roles(ARRAY['admin','accountant']);
  SELECT id INTO v_id FROM public.payment_clearing_settlements WHERE idempotency_key = p_idempotency_key;
  IF v_id IS NOT NULL THEN RETURN v_id; END IF;
  IF p_clearing_account_code NOT IN ('1020','1030','1040') THEN RAISE EXCEPTION 'Unknown clearing account'; END IF;
  IF p_gross_amount IS NULL OR p_gross_amount <= 0 OR COALESCE(p_fee_amount,0) < 0 OR COALESCE(p_fee_amount,0) >= p_gross_amount THEN
    RAISE EXCEPTION 'Enter a positive gross amount with fees lower than it';
  END IF;
  IF btrim(COALESCE(p_provider_reference,'')) = '' OR btrim(COALESCE(p_bank_reference,'')) = '' THEN
    RAISE EXCEPTION 'Provider and bank references are required';
  END IF;
  v_acct := public._acct(p_clearing_account_code);
  PERFORM pg_advisory_xact_lock(hashtext('clearing:' || p_clearing_account_code));
  SELECT COALESCE(sum(debit - credit),0) INTO v_bal FROM public.journal_lines WHERE account_id = v_acct;
  IF round(p_gross_amount,2) > round(v_bal,2) THEN RAISE EXCEPTION 'Settlement exceeds the clearing balance (%)', round(v_bal,2); END IF;
  INSERT INTO public.payment_clearing_settlements (clearing_account_id, gross_amount, fee_amount, net_amount, settled_on,
    provider_reference, bank_reference, notes, idempotency_key, created_by)
  VALUES (v_acct, round(p_gross_amount,2), round(COALESCE(p_fee_amount,0),2), round(p_gross_amount - COALESCE(p_fee_amount,0),2),
    p_settled_on, btrim(p_provider_reference), btrim(p_bank_reference), p_notes, p_idempotency_key, auth.uid())
  RETURNING id INTO v_id;
  v_je := public._post_journal(p_settled_on, 'Clearing settlement ' || btrim(p_provider_reference), 'clearing_settlement', v_id,
    jsonb_build_array(
      jsonb_build_object('code','1010','debit', p_gross_amount - COALESCE(p_fee_amount,0)),
      jsonb_build_object('code','6900','debit', COALESCE(p_fee_amount,0)),
      jsonb_build_object('code', p_clearing_account_code, 'credit', p_gross_amount)));
  UPDATE public.payment_clearing_settlements SET journal_entry_id = v_je WHERE id = v_id;
  RETURN v_id;
END $$;

REVOKE EXECUTE ON FUNCTION public._acct(text), public._method_account(payment_method), public._post_journal(date,text,text,uuid,jsonb),
  public._require_roles(text[]), public._next_number(text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.create_invoice_draft(uuid,date,date,text,text,boolean,numeric,numeric,numeric,numeric,jsonb),
  public.issue_invoice(uuid), public.record_invoice_payment(uuid,uuid,numeric,payment_method,text,text,uuid),
  public.create_receipt_with_payment(uuid,uuid,uuid,numeric,payment_method,uuid,text,text,text,text,text,text),
  public.void_receipt_and_reconcile(uuid), public.get_customer_account_balances(date,uuid),
  public.get_payment_clearing_balances(), public.get_payment_clearing_settlements(),
  public.settle_payment_clearing_account(text,numeric,numeric,date,text,text,uuid,text), public.current_business_id() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_invoice_draft(uuid,date,date,text,text,boolean,numeric,numeric,numeric,numeric,jsonb),
  public.issue_invoice(uuid), public.record_invoice_payment(uuid,uuid,numeric,payment_method,text,text,uuid),
  public.create_receipt_with_payment(uuid,uuid,uuid,numeric,payment_method,uuid,text,text,text,text,text,text),
  public.void_receipt_and_reconcile(uuid), public.get_customer_account_balances(date,uuid),
  public.get_payment_clearing_balances(), public.get_payment_clearing_settlements(),
  public.settle_payment_clearing_account(text,numeric,numeric,date,text,text,uuid,text), public.current_business_id() TO authenticated, service_role;