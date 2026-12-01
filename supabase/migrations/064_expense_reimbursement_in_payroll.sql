-- ==============================================================================
-- 064: APPROVED EXPENSE CLAIMS ARE PAID THROUGH PAYROLL
-- ==============================================================================
-- Inspected first:
--   * expense_claims (001) : draft -> submitted -> approved / rejected -> paid.
--     guard_expense_claim() (056) governs every status change; "paid" was a
--     separate manual step ("Mark paid", Assistant Manager and above).
--   * Payslips are not stored (029/052). index.html builds them from salary
--     history + attendance, or from the amounts a Partner entered in
--     employee_payslip_components (052). Approved and paid claims of the claim
--     month were shown under a separate "Reimbursements" block, computed live,
--     with no record of which payslip carried which claim.
--
-- New workflow:  Submitted -> Approved -> Included in Payroll   (or Rejected)
--
-- 1. employee_payslip_components becomes the payroll record of one employee for
--    one month (one row per employee per month, as before). New columns:
--      expense_reimbursement  total of the claims included - fixed at finalisation
--      finalized_at / _by     when / by whom the payroll was finalised
--    A row may now exist without any entered amounts (a finalised
--    attendance-based payslip); the app treats a row as "entered amounts" only
--    when at least one amount is filled in.
-- 2. expense_claims gets status 'included_in_payroll' and the link to the
--    payroll that paid it: payroll_month, payslip_id, included_at, included_by.
--    A claim has one payslip_id, so it can be in at most one payroll.
-- 3. finalize_payroll(profile, month)  - Partner only. In one transaction:
--      locks / creates the month's payroll row (refuses if already finalised),
--      takes every APPROVED claim of that employee for that month or earlier
--      that is in no payroll yet, links it to the row and sets it to
--      'included_in_payroll', and stores the total on the row.
--    Running it again for a finalised month is refused, and an included claim is
--    never picked up again - so a reimbursement can never be added twice.
--    A claim approved after its month was finalised is picked up by the next
--    month that is finalised ("next applicable payroll").
-- 4. reopen_payroll(profile, month, reason) - Partner only, reason required:
--    the authorised payroll adjustment. Releases the claims of that payroll back
--    to 'approved' and un-finalises the row, so it can be corrected and
--    finalised again. Recorded in approval_events with the reason.
-- 5. Guards: nobody can set a claim to 'paid' or 'included_in_payroll', or
--    change the payroll link, directly. A finalised payroll row cannot be edited
--    (except its payment date) or deleted until it is reopened.
-- 6. Existing data (nothing is deleted):
--      * approved / paid claims of months BEFORE the current month were already
--        shown on that month's payslip -> 'included_in_payroll', payroll_month =
--        claim month, payslip_id NULL (legacy, no stored payroll row);
--        paid_by / paid_at are kept as history.
--      * approved claims of the current month stay 'approved' and go into the
--        next finalised payroll.
--      * paid claims of the current month were paid by hand -> they stay 'paid'
--        (kept as a legacy, read-only status) and never enter payroll.
-- 7. Receipts: expense_claim_lines.receipt_path / receipt_name, files in the
--    private Storage bucket 'expense-receipts' under <org>/<profile>/... .
--    Readable by whoever can read the claim; uploaded by its owner.
--
-- Reimbursements are never part of CTC, Basic or any statutory figure: they are
-- stored only in expense_reimbursement and added to the net amount payable.
--
-- Re-runnable. Apply with:
--   supabase db query --linked -f supabase/migrations/064_expense_reimbursement_in_payroll.sql
-- ==============================================================================

BEGIN;

-- ---- 1. payroll record ---------------------------------------------------------
ALTER TABLE employee_payslip_components
  ADD COLUMN IF NOT EXISTS expense_reimbursement NUMERIC(12,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS finalized_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS finalized_by UUID REFERENCES profiles(id) ON DELETE SET NULL;

ALTER TABLE employee_payslip_components DROP CONSTRAINT IF EXISTS chk_payslip_components_reimbursement;
ALTER TABLE employee_payslip_components ADD CONSTRAINT chk_payslip_components_reimbursement CHECK (
  expense_reimbursement >= 0
  AND (finalized_at IS NOT NULL OR (expense_reimbursement = 0 AND finalized_by IS NULL))
);

-- ---- 2. claim -> payroll link ----------------------------------------------------
ALTER TABLE expense_claims
  ADD COLUMN IF NOT EXISTS payroll_month DATE,
  ADD COLUMN IF NOT EXISTS payslip_id UUID REFERENCES employee_payslip_components(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS included_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS included_by UUID REFERENCES profiles(id) ON DELETE SET NULL;

-- Replace the status CHECK (001, inline - name looked up rather than assumed).
DO $$
DECLARE r RECORD;
BEGIN
  FOR r IN SELECT conname FROM pg_constraint
            WHERE conrelid = 'expense_claims'::regclass AND contype = 'c'
              AND pg_get_constraintdef(oid) ILIKE '%status%'
              AND pg_get_constraintdef(oid) ILIKE '%paid%'
  LOOP
    EXECUTE format('ALTER TABLE expense_claims DROP CONSTRAINT %I', r.conname);
  END LOOP;
END $$;
ALTER TABLE expense_claims ADD CONSTRAINT chk_expense_claims_status CHECK (
  status IN ('draft', 'submitted', 'approved', 'rejected', 'included_in_payroll', 'paid')
);
ALTER TABLE expense_claims DROP CONSTRAINT IF EXISTS chk_expense_claims_payroll;
ALTER TABLE expense_claims ADD CONSTRAINT chk_expense_claims_payroll CHECK (
  ((status = 'included_in_payroll') = (payroll_month IS NOT NULL))
  AND (payslip_id IS NULL OR status = 'included_in_payroll')
  AND (payroll_month IS NULL OR EXTRACT(DAY FROM payroll_month) = 1)
);

CREATE INDEX IF NOT EXISTS idx_claims_payslip ON expense_claims (payslip_id) WHERE payslip_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_claims_profile_status ON expense_claims (profile_id, status);

-- ---- 3. audit trail: new action ------------------------------------------------
-- 057 body + 'included_in_payroll' (same constraint name).
ALTER TABLE approval_events DROP CONSTRAINT IF EXISTS approval_events_action_check;
ALTER TABLE approval_events ADD CONSTRAINT approval_events_action_check
  CHECK (action IN ('submitted', 'self_certified', 'approved', 'rejected', 'reopened', 'cancelled', 'paid',
                    'responded', 'resolved', 'included_in_payroll'));

-- 056 body + 'included_in_payroll', the payroll in the detail, and the reason a
-- partner gave when reopening a payroll (passed in app.approval_reason).
CREATE OR REPLACE FUNCTION approval_events_claims()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_action TEXT;
BEGIN
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN RETURN NULL; END IF;
  v_action := CASE NEW.status WHEN 'submitted' THEN 'submitted' WHEN 'approved' THEN
                                CASE WHEN OLD.status = 'submitted' THEN 'approved' ELSE 'reopened' END
                              WHEN 'rejected' THEN 'rejected' WHEN 'paid' THEN 'paid'
                              WHEN 'included_in_payroll' THEN 'included_in_payroll' ELSE 'reopened' END;
  PERFORM approval_log(NEW.organization_id, 'expense_claim', NEW.id::text, NEW.profile_id, v_action,
    OLD.status, NEW.status,
    COALESCE(auth_profile_id(),
             CASE WHEN NEW.status = 'paid' THEN NEW.paid_by
                  WHEN NEW.status = 'included_in_payroll' THEN NEW.included_by
                  ELSE NEW.approved_by END,
             NEW.profile_id),
    NULLIF(current_setting('app.approval_reason', true), ''),
    jsonb_strip_nulls(jsonb_build_object('claim_month', NEW.claim_month,
                                         'payroll_month', COALESCE(NEW.payroll_month, OLD.payroll_month),
                                         'payslip_id', COALESCE(NEW.payslip_id, OLD.payslip_id))));
  RETURN NULL;
END;
$$;

-- ---- 4. existing claims (see header, point 6) ------------------------------------
SELECT set_config('app.approval_reason',
  'Shown on the payslip of its claim month before payroll tracking (064)', true);
UPDATE expense_claims
   SET status = 'included_in_payroll',
       payroll_month = to_date(claim_month || '-01', 'YYYY-MM-DD'),
       included_at = COALESCE(paid_at, approved_at, updated_at),
       included_by = COALESCE(paid_by, approved_by)
 WHERE status IN ('approved', 'paid')
   AND claim_month < to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM');
SELECT set_config('app.approval_reason', '', true);

-- ---- 5. guard: claims ------------------------------------------------------------
-- 056 body, minus the manual "paid" step, and the payroll columns are never
-- changed by a signed-in user (only finalize_payroll / reopen_payroll, which run
-- as the function owner and so pass the first line).
CREATE OR REPLACE FUNCTION guard_expense_claim()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
DECLARE
  v_me UUID := auth_profile_id();
  v_fixed BOOLEAN;
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') THEN RETURN NEW; END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'draft' OR NEW.submitted_at IS NOT NULL OR NEW.approved_by IS NOT NULL
       OR NEW.approved_at IS NOT NULL OR NEW.paid_by IS NOT NULL OR NEW.paid_at IS NOT NULL
       OR NEW.payroll_month IS NOT NULL OR NEW.payslip_id IS NOT NULL
       OR NEW.included_at IS NOT NULL OR NEW.included_by IS NOT NULL THEN
      RAISE EXCEPTION 'A new claim starts as a draft.' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;
  IF NEW.profile_id IS DISTINCT FROM OLD.profile_id OR NEW.organization_id IS DISTINCT FROM OLD.organization_id
     OR NEW.claim_month IS DISTINCT FROM OLD.claim_month THEN
    RAISE EXCEPTION 'That change to a claim is not allowed.' USING ERRCODE = '42501';
  END IF;
  v_fixed := NEW.paid_by IS NOT DISTINCT FROM OLD.paid_by AND NEW.paid_at IS NOT DISTINCT FROM OLD.paid_at
         AND NEW.payroll_month IS NOT DISTINCT FROM OLD.payroll_month AND NEW.payslip_id IS NOT DISTINCT FROM OLD.payslip_id
         AND NEW.included_at IS NOT DISTINCT FROM OLD.included_at AND NEW.included_by IS NOT DISTINCT FROM OLD.included_by;

  -- owner: edit a draft, submit it
  IF OLD.profile_id = v_me AND OLD.status = 'draft' AND NEW.status IN ('draft', 'submitted') AND v_fixed
     AND NEW.approved_by IS NOT DISTINCT FROM OLD.approved_by AND NEW.approved_at IS NOT DISTINCT FROM OLD.approved_at THEN
    RETURN NEW;
  END IF;
  -- approver: Partner, or Assistant Manager / Manager above the owner; never their own
  IF OLD.status = 'submitted' AND NEW.status IN ('approved', 'rejected')
     AND approval_can_decide(OLD.profile_id) AND NEW.approved_by = v_me AND v_fixed
     AND NEW.submitted_at IS NOT DISTINCT FROM OLD.submitted_at THEN
    RETURN NEW;
  END IF;
  -- Approved claims are paid through payroll (finalize_payroll); there is no
  -- separate payment step any more.
  RAISE EXCEPTION 'That claim status change is not allowed.' USING ERRCODE = '42501';
END;
$$;
REVOKE ALL ON FUNCTION guard_expense_claim() FROM PUBLIC, anon, authenticated;

-- Reading: 056 policy, with included claims beside approved / paid ones.
DROP POLICY IF EXISTS expense_claims_select ON expense_claims;
CREATE POLICY expense_claims_select ON expense_claims FOR SELECT TO authenticated
  USING (organization_id = auth_org_id() AND (
    profile_id = auth_profile_id()
    OR approval_can_view(profile_id)
    OR approved_by = auth_profile_id()
    OR paid_by = auth_profile_id()
    OR (status IN ('approved', 'paid', 'included_in_payroll') AND (auth_rank() >= 60 OR auth_role() = 'accounts')
        AND auth_profile_visible(profile_id))));

-- ---- 6. guard: payroll rows --------------------------------------------------------
CREATE OR REPLACE FUNCTION guard_payslip_components()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.finalized_at IS NOT NULL OR NEW.finalized_by IS NOT NULL OR NEW.expense_reimbursement <> 0 THEN
      RAISE EXCEPTION 'Payroll is finalised with finalize_payroll().' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;
  IF TG_OP = 'DELETE' THEN
    IF OLD.finalized_at IS NOT NULL THEN
      RAISE EXCEPTION 'This payroll is finalised. Reopen it before removing it.' USING ERRCODE = '42501';
    END IF;
    RETURN OLD;
  END IF;
  IF NEW.finalized_at IS DISTINCT FROM OLD.finalized_at OR NEW.finalized_by IS DISTINCT FROM OLD.finalized_by
     OR NEW.expense_reimbursement IS DISTINCT FROM OLD.expense_reimbursement
     OR NEW.profile_id IS DISTINCT FROM OLD.profile_id OR NEW.salary_month IS DISTINCT FROM OLD.salary_month
     OR NEW.organization_id IS DISTINCT FROM OLD.organization_id THEN
    RAISE EXCEPTION 'That change to a payroll is not allowed.' USING ERRCODE = '42501';
  END IF;
  -- Finalised: only the date of payment may still be recorded.
  IF OLD.finalized_at IS NOT NULL AND (
       NEW.basic IS DISTINCT FROM OLD.basic OR NEW.sa IS DISTINCT FROM OLD.sa OR NEW.la IS DISTINCT FROM OLD.la
    OR NEW.ca IS DISTINCT FROM OLD.ca OR NEW.hra IS DISTINCT FROM OLD.hra OR NEW.tds IS DISTINCT FROM OLD.tds
    OR NEW.pf IS DISTINCT FROM OLD.pf OR NEW.pt IS DISTINCT FROM OLD.pt
    OR NEW.other_deductions IS DISTINCT FROM OLD.other_deductions
    OR NEW.other_deduction_remark IS DISTINCT FROM OLD.other_deduction_remark) THEN
    RAISE EXCEPTION 'This payroll is finalised. Reopen it before changing the amounts.' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION guard_payslip_components() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_guard_payslip_components ON employee_payslip_components;
CREATE TRIGGER trg_guard_payslip_components BEFORE INSERT OR UPDATE OR DELETE ON employee_payslip_components
  FOR EACH ROW EXECUTE FUNCTION guard_payslip_components();

-- ---- 7. finalise / reopen ---------------------------------------------------------
CREATE OR REPLACE FUNCTION finalize_payroll(p_profile UUID, p_month DATE)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_org   UUID := auth_org_id();
  v_me    UUID := auth_profile_id();
  v_month DATE := date_trunc('month', p_month)::date;
  v_row   employee_payslip_components%ROWTYPE;
  v_ids   UUID[];
  v_total NUMERIC(12,2);
BEGIN
  IF NOT auth_is_partner() THEN
    RAISE EXCEPTION 'Only Partners can finalise payroll.' USING ERRCODE = '42501';
  END IF;
  IF p_month IS NULL OR v_month > date_trunc('month', now() AT TIME ZONE 'Asia/Kolkata')::date THEN
    RAISE EXCEPTION 'Payroll cannot be finalised for a future month.' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM profiles WHERE id = p_profile AND organization_id = v_org) THEN
    RAISE EXCEPTION 'Employee not found.' USING ERRCODE = '42501';
  END IF;

  INSERT INTO employee_payslip_components (organization_id, profile_id, salary_month, created_by, updated_by)
  VALUES (v_org, p_profile, v_month, v_me, v_me)
  ON CONFLICT (profile_id, salary_month) DO NOTHING;

  SELECT * INTO v_row FROM employee_payslip_components
   WHERE profile_id = p_profile AND salary_month = v_month AND organization_id = v_org
   FOR UPDATE;
  IF v_row.finalized_at IS NOT NULL THEN
    RAISE EXCEPTION 'Payroll for this month is already finalised.' USING ERRCODE = '23505';
  END IF;

  -- Approved claims of this month or earlier that are in no payroll yet.
  -- FOR UPDATE: a concurrent finalisation of another month waits, then skips them.
  SELECT array_agg(id) INTO v_ids FROM (
    SELECT c.id FROM expense_claims c
     WHERE c.organization_id = v_org AND c.profile_id = p_profile
       AND c.status = 'approved' AND c.payslip_id IS NULL
       AND c.claim_month <= to_char(v_month, 'YYYY-MM')
     FOR UPDATE
  ) s;

  SELECT COALESCE(sum(l.amount), 0) INTO v_total
    FROM expense_claim_lines l WHERE l.claim_id = ANY (COALESCE(v_ids, '{}'));

  UPDATE expense_claims
     SET status = 'included_in_payroll', payroll_month = v_month, payslip_id = v_row.id,
         included_at = now(), included_by = v_me
   WHERE id = ANY (COALESCE(v_ids, '{}'));

  UPDATE employee_payslip_components
     SET expense_reimbursement = v_total, finalized_at = now(), finalized_by = v_me,
         updated_at = now(), updated_by = v_me
   WHERE id = v_row.id;

  RETURN jsonb_build_object('payslip_id', v_row.id, 'expense_reimbursement', v_total,
                            'claim_ids', to_jsonb(COALESCE(v_ids, '{}')));
END;
$$;
REVOKE ALL ON FUNCTION finalize_payroll(uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION finalize_payroll(uuid, date) TO authenticated;

CREATE OR REPLACE FUNCTION reopen_payroll(p_profile UUID, p_month DATE, p_reason TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_org   UUID := auth_org_id();
  v_me    UUID := auth_profile_id();
  v_month DATE := date_trunc('month', p_month)::date;
  v_row   employee_payslip_components%ROWTYPE;
  v_n     INTEGER;
BEGIN
  IF NOT auth_is_partner() THEN
    RAISE EXCEPTION 'Only Partners can reopen payroll.' USING ERRCODE = '42501';
  END IF;
  IF length(btrim(COALESCE(p_reason, ''))) < 5 THEN
    RAISE EXCEPTION 'Give a reason for reopening this payroll.' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_row FROM employee_payslip_components
   WHERE profile_id = p_profile AND salary_month = v_month AND organization_id = v_org
   FOR UPDATE;
  IF NOT FOUND OR v_row.finalized_at IS NULL THEN
    RAISE EXCEPTION 'This payroll is not finalised.' USING ERRCODE = '22023';
  END IF;

  PERFORM set_config('app.approval_reason', 'Payroll ' || to_char(v_month, 'Mon YYYY') || ' reopened: ' || btrim(p_reason), true);
  UPDATE expense_claims
     SET status = 'approved', payroll_month = NULL, payslip_id = NULL, included_at = NULL, included_by = NULL
   WHERE payslip_id = v_row.id;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  PERFORM set_config('app.approval_reason', '', true);

  UPDATE employee_payslip_components
     SET expense_reimbursement = 0, finalized_at = NULL, finalized_by = NULL,
         updated_at = now(), updated_by = v_me
   WHERE id = v_row.id;

  RETURN jsonb_build_object('payslip_id', v_row.id, 'released_claims', v_n);
END;
$$;
REVOKE ALL ON FUNCTION reopen_payroll(uuid, date, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION reopen_payroll(uuid, date, text) TO authenticated;

-- ---- 8. receipts ---------------------------------------------------------------------
ALTER TABLE expense_claim_lines
  ADD COLUMN IF NOT EXISTS receipt_path TEXT,
  ADD COLUMN IF NOT EXISTS receipt_name TEXT;
ALTER TABLE expense_claim_lines DROP CONSTRAINT IF EXISTS chk_claim_lines_receipt;
ALTER TABLE expense_claim_lines ADD CONSTRAINT chk_claim_lines_receipt CHECK (
  (receipt_path IS NULL OR length(receipt_path) <= 300)
  AND (receipt_name IS NULL OR length(receipt_name) <= 200)
);

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('expense-receipts', 'expense-receipts', false, 5242880,
        ARRAY['image/jpeg', 'image/png', 'image/webp', 'image/heic', 'application/pdf'])
ON CONFLICT (id) DO NOTHING;

-- Upload / remove: only into your own folder <org>/<profile>/...
DROP POLICY IF EXISTS expense_receipts_insert ON storage.objects;
CREATE POLICY expense_receipts_insert ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'expense-receipts'
              AND (storage.foldername(name))[1] = auth_org_id()::text
              AND (storage.foldername(name))[2] = auth_profile_id()::text);
DROP POLICY IF EXISTS expense_receipts_delete ON storage.objects;
CREATE POLICY expense_receipts_delete ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'expense-receipts'
         AND (storage.foldername(name))[1] = auth_org_id()::text
         AND (storage.foldername(name))[2] = auth_profile_id()::text);
-- Read: your own files, and a receipt attached to a claim you can read
-- (expense_claims RLS applies inside the subquery). The file must sit in the
-- claim owner's folder, so a line can never point at someone else's file.
DROP POLICY IF EXISTS expense_receipts_select ON storage.objects;
CREATE POLICY expense_receipts_select ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'expense-receipts'
         AND (storage.foldername(name))[1] = auth_org_id()::text
         AND ((storage.foldername(name))[2] = auth_profile_id()::text
              OR EXISTS (SELECT 1 FROM expense_claim_lines l JOIN expense_claims c ON c.id = l.claim_id
                          WHERE l.receipt_path = storage.objects.name
                            AND c.profile_id::text = (storage.foldername(storage.objects.name))[2])));

COMMIT;
