-- ============================================================================
-- V1 Upgrade: نظام خصم المنفذ الجزئي في الاستردادات (مطابق لـ V2)
-- يضيف: keep (بدون خصم) / waive (خصم كامل) / custom (خصم جزئي بمبلغ أو نسبة %)
-- ============================================================================

ALTER TABLE public.line_refunds
  ADD COLUMN IF NOT EXISTS exec_deduction_mode text NOT NULL DEFAULT 'waive',
  ADD COLUMN IF NOT EXISTS exec_deduction_pct numeric NOT NULL DEFAULT 100,
  ADD COLUMN IF NOT EXISTS exec_deduction_amount numeric NOT NULL DEFAULT 0;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'line_refunds_exec_mode_check') THEN
    ALTER TABLE public.line_refunds
      ADD CONSTRAINT line_refunds_exec_mode_check CHECK (exec_deduction_mode IN ('keep', 'waive', 'custom'));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'line_refunds_exec_pct_check') THEN
    ALTER TABLE public.line_refunds
      ADD CONSTRAINT line_refunds_exec_pct_check CHECK (exec_deduction_pct >= 0 AND exec_deduction_pct <= 100);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'line_refunds_exec_amt_check') THEN
    ALTER TABLE public.line_refunds
      ADD CONSTRAINT line_refunds_exec_amt_check CHECK (exec_deduction_amount >= 0);
  END IF;
END $$;

-- ترحيل البيانات القديمة بشكل آمن
UPDATE public.line_refunds
SET
  exec_deduction_mode = CASE WHEN COALESCE(exec_forfeit, true) THEN 'waive' ELSE 'keep' END,
  exec_deduction_pct = CASE WHEN COALESCE(exec_forfeit, true) AND COALESCE(exec_amount, 0) > 0 THEN 100 ELSE 0 END,
  exec_deduction_amount = CASE WHEN COALESCE(exec_forfeit, true) THEN GREATEST(COALESCE(exec_amount, 0), 0) ELSE 0 END
WHERE exec_deduction_amount = 0
  AND exec_deduction_mode = 'waive';

-- 1) دالة ضبط خصم المنفذ (كلي / جزئي / بدون خصم) — للمدير فقط
CREATE OR REPLACE FUNCTION public.set_line_refund_exec_deduction(
  p_id bigint,
  p_exec_mode text DEFAULT 'waive',
  p_exec_deduction_pct numeric DEFAULT NULL,
  p_exec_deduction_amount numeric DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_rf public.line_refunds%rowtype;
  v_mode text;
  v_exec_amt numeric;
  v_pct numeric := 0;
  v_deduct numeric := 0;
  v_forfeit boolean := false;
BEGIN
  IF NOT public.is_manager() THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;

  v_mode := COALESCE(NULLIF(trim(lower(p_exec_mode)), ''), 'waive');
  IF v_mode NOT IN ('keep', 'waive', 'custom') THEN
    RAISE EXCEPTION 'وضع خصم المنفذ غير صحيح: %', v_mode;
  END IF;

  SELECT * INTO v_rf
  FROM public.line_refunds
  WHERE id = p_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'طلب الاسترداد غير موجود';
  END IF;

  v_exec_amt := GREATEST(COALESCE(v_rf.exec_amount, 0), 0);

  IF v_rf.status = 'rejected' OR v_exec_amt <= 0 OR v_mode = 'keep' THEN
    v_mode := 'keep';
    v_pct := 0;
    v_deduct := 0;
    v_forfeit := false;
  ELSIF v_mode = 'waive' THEN
    v_pct := 100;
    v_deduct := v_exec_amt;
    v_forfeit := true;
  ELSE
    IF p_exec_deduction_amount IS NOT NULL THEN
      IF p_exec_deduction_amount < 0 OR p_exec_deduction_amount > v_exec_amt THEN
        RAISE EXCEPTION 'مبلغ الخصم من المنفذ يجب أن يكون بين 0 و %', v_exec_amt;
      END IF;
      v_deduct := round(p_exec_deduction_amount, 2);
      v_pct := round((v_deduct / v_exec_amt) * 100, 2);
    ELSIF p_exec_deduction_pct IS NOT NULL THEN
      IF p_exec_deduction_pct < 0 OR p_exec_deduction_pct > 100 THEN
        RAISE EXCEPTION 'نسبة الخصم من المنفذ يجب أن تكون بين 0 و 100';
      END IF;
      v_pct := round(p_exec_deduction_pct, 2);
      v_deduct := round(v_exec_amt * (v_pct / 100.0), 2);
    ELSE
      RAISE EXCEPTION 'الخصم الجزئي يتطلب تحديد مبلغ أو نسبة مئوية';
    END IF;
    v_forfeit := (v_deduct >= v_exec_amt);
  END IF;

  UPDATE public.line_refunds
  SET
    exec_deduction_mode = v_mode,
    exec_deduction_pct = v_pct,
    exec_deduction_amount = v_deduct,
    exec_forfeit = v_forfeit
  WHERE id = p_id;
END;
$$;

-- 2) دالة البتّ في طلب الاسترداد مع دعم الخصم الجزئي (تحافظ على كل منطق decide_line_refund الحالي)
CREATE OR REPLACE FUNCTION public.decide_line_refund_v2(
  p_id bigint,
  p_approve boolean,
  p_exec_mode text DEFAULT 'waive',
  p_exec_deduction_pct numeric DEFAULT NULL,
  p_exec_deduction_amount numeric DEFAULT NULL,
  p_note text DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_mode text;
BEGIN
  IF NOT public.is_manager() THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;

  v_mode := COALESCE(NULLIF(trim(lower(p_exec_mode)), ''), 'waive');
  IF v_mode NOT IN ('keep', 'waive', 'custom') THEN
    RAISE EXCEPTION 'وضع خصم المنفذ غير صحيح: %', v_mode;
  END IF;

  PERFORM public.decide_line_refund(
    p_id,
    p_approve,
    (p_approve AND v_mode = 'waive'),
    p_note
  );

  PERFORM public.set_line_refund_exec_deduction(
    p_id,
    CASE WHEN p_approve THEN v_mode ELSE 'keep' END,
    p_exec_deduction_pct,
    p_exec_deduction_amount
  );
END;
$$;

REVOKE ALL ON FUNCTION public.set_line_refund_exec_deduction(bigint, text, numeric, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_line_refund_exec_deduction(bigint, text, numeric, numeric) TO authenticated;

REVOKE ALL ON FUNCTION public.decide_line_refund_v2(bigint, boolean, text, numeric, numeric, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.decide_line_refund_v2(bigint, boolean, text, numeric, numeric, text) TO authenticated;

-- 3) تحديث بوابة المنفذ الخارجي لعرض قيمة الخصم الجزئي بدقة
CREATE OR REPLACE FUNCTION public.partner_get_refunds()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_name text;
BEGIN
  IF v_uid IS NULL OR coalesce(public.my_role(), '') <> 'partner' THEN
    RAISE EXCEPTION 'غير مصرح';
  END IF;

  SELECT nullif(btrim(partner_name), '') INTO v_name FROM public.user_roles WHERE user_id = v_uid;
  IF v_name IS NULL THEN
    RETURN jsonb_build_object('partner_name', null, 'refunds', '[]'::jsonb);
  END IF;

  RETURN jsonb_build_object(
    'partner_name', v_name,
    'refunds', coalesce((
      SELECT jsonb_agg(
        jsonb_build_object(
          'id', r.id,
          'line_id', r.line_id,
          'transaction_id', l.transaction_id,
          'kind', r.kind,
          'qty', r.qty,
          'line_qty', coalesce(l.qty, 1),
          'exec_amount', coalesce(r.exec_amount, 0),
          'exec_forfeit', coalesce(r.exec_forfeit, true),
          'exec_deduction_mode', coalesce(r.exec_deduction_mode, CASE WHEN coalesce(r.exec_forfeit, true) THEN 'waive' ELSE 'keep' END),
          'exec_deduction_amount', coalesce(r.exec_deduction_amount, CASE WHEN coalesce(r.exec_forfeit, true) THEN coalesce(r.exec_amount, 0) ELSE 0 END),
          'reason', r.reason,
          'decided_at', r.decided_at
        ) ORDER BY r.decided_at DESC NULLS LAST, r.id DESC
      )
      FROM public.line_refunds r
      JOIN public.request_lines l ON l.id = r.line_id
      WHERE r.status = 'approved'
        AND btrim(coalesce(l.executor, '')) = v_name
        AND l.deleted_at IS NULL
    ), '[]'::jsonb)
  );
END;
$$;
