-- ==============================================================================
-- 078: EMPLOYEE GENDER, CTC SALARY BREAKDOWN AND PROFESSIONAL TAX
-- ==============================================================================
-- Inspected first:
--   * profiles has no gender column.
--   * employee_salary_history (009/028) holds one row per effective date:
--     monthly_ctc + company. Add / Edit Employee writes it.
--   * employee_payslip_components (052/064) is the payroll record of one
--     employee for one month: partner-typed amounts (basic, sa, la, ca, hra,
--     tds, pf, pt, other_deductions) and finalisation (finalize_payroll, last
--     redefined in 074). Months without typed amounts show the attendance-based
--     payslip, computed in the app.
--
-- 1. profiles.gender  'male' | 'female'. NULL is allowed so every existing
--    employee stays valid; the app requires it on Add / Edit Employee, and a
--    month that needs Professional Tax cannot be finalised without it.
-- 2. employee_salary_history.pf / tds: the employee's monthly PF and TDS,
--    entered by hand (never calculated). Both NULL = a salary record from
--    before 078: its months keep the existing payslip exactly as before. Both
--    set = the CTC breakdown applies from that record's effective date.
-- 3. payroll_professional_tax(gender, monthly CTC, payroll month) - Maharashtra:
--      Male   : <= 7,500 -> 0 ; > 7,500 and <= 10,000 -> 175 ; > 10,000 -> 200
--               (300 in February when > 10,000)
--      Female : <= 25,000 -> 0 ; > 25,000 -> 200 (300 in February)
--    payroll_ctc_breakdown(ctc, gender, month, pf, tds) -> jsonb:
--      basic = 50%, hra = 25%, sa = 12.5% of the CTC (each rounded to paise);
--      oa (Other Allowance, 12.5%) = CTC - basic - hra - sa, so the four
--      always add up to exactly 100% of the CTC.
--      total_deductions = pf + tds + pt ; net = total_earnings - total_deductions.
--    index.html (ctcBreakdown / professionalTax) uses the same rules and rounding.
-- 4. employee_payslip_components: structure = 'ctc_breakdown' marks a payroll
--    row whose amounts come from the breakdown. New columns oa and the inputs
--    used: monthly_ctc, gender. A BEFORE trigger recalculates every derived
--    amount on the server for such a row, so a client can only choose PF and
--    TDS (and the payment date) - never Basic, HRA, the allowances or PT.
--    Partner-typed amounts (structure NULL, 052) are refused for a month that
--    the breakdown applies to.
-- 5. A finalised row keeps the amounts stored when it was finalised: changing
--    the employee's CTC, gender, PF or TDS later never changes a finalised
--    payslip. finalize_payroll() (074 body) marks the row 'ctc_breakdown'
--    when the breakdown applies, so the trigger stores the amounts at that
--    moment. reopen_payroll() is unchanged; finalising again stores them again.
--
-- No existing row is changed. Re-runnable. Apply with:
--   supabase db query --linked -f supabase/migrations/078_salary_breakdown_gender_pt.sql
-- ==============================================================================

BEGIN;

-- ---- 1. gender ------------------------------------------------------------------
ALTER TABLE profiles ADD COLUMN IF NOT EXISTS gender TEXT;
ALTER TABLE profiles DROP CONSTRAINT IF EXISTS chk_profiles_gender;
ALTER TABLE profiles ADD CONSTRAINT chk_profiles_gender CHECK (gender IS NULL OR gender IN ('male', 'female'));
COMMENT ON COLUMN profiles.gender IS 'male / female (078). Used for Professional Tax. NULL on employees added before 078 until edited.';

-- ---- 2. PF / TDS on the salary record ----------------------------------------------
ALTER TABLE employee_salary_history
  ADD COLUMN IF NOT EXISTS pf  NUMERIC(12,2),
  ADD COLUMN IF NOT EXISTS tds NUMERIC(12,2);
ALTER TABLE employee_salary_history DROP CONSTRAINT IF EXISTS chk_salary_pf_tds;
ALTER TABLE employee_salary_history ADD CONSTRAINT chk_salary_pf_tds CHECK (
  (pf IS NULL) = (tds IS NULL) AND COALESCE(pf, 0) >= 0 AND COALESCE(tds, 0) >= 0
);
COMMENT ON COLUMN employee_salary_history.pf  IS 'Monthly PF, entered by hand (078). NULL with tds = record from before the CTC breakdown.';
COMMENT ON COLUMN employee_salary_history.tds IS 'Monthly TDS, entered by hand (078). NULL with pf = record from before the CTC breakdown.';

-- ---- 3. calculation -------------------------------------------------------------------
CREATE OR REPLACE FUNCTION payroll_professional_tax(p_gender TEXT, p_monthly_ctc NUMERIC, p_month DATE)
RETURNS NUMERIC LANGUAGE sql IMMUTABLE AS $$
  SELECT (CASE
    WHEN p_monthly_ctc IS NULL OR p_month IS NULL THEN NULL
    WHEN p_gender = 'male' THEN
      CASE WHEN p_monthly_ctc <= 7500  THEN 0
           WHEN p_monthly_ctc <= 10000 THEN 175
           WHEN EXTRACT(MONTH FROM p_month) = 2 THEN 300
           ELSE 200 END
    WHEN p_gender = 'female' THEN
      CASE WHEN p_monthly_ctc <= 25000 THEN 0
           WHEN EXTRACT(MONTH FROM p_month) = 2 THEN 300
           ELSE 200 END
    ELSE NULL                                 -- gender not recorded: PT cannot be worked out
  END)::numeric(12,2)
$$;

CREATE OR REPLACE FUNCTION payroll_ctc_breakdown(p_ctc NUMERIC, p_gender TEXT, p_month DATE, p_pf NUMERIC, p_tds NUMERIC)
RETURNS JSONB LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  v_ctc   NUMERIC(12,2) := COALESCE(p_ctc, 0);
  v_basic NUMERIC(12,2) := round(v_ctc * 0.5, 2);
  v_hra   NUMERIC(12,2) := round(v_ctc * 0.25, 2);
  v_sa    NUMERIC(12,2) := round(v_ctc * 0.125, 2);
  v_oa    NUMERIC(12,2);
  v_pt    NUMERIC(12,2) := payroll_professional_tax(p_gender, v_ctc, p_month);
  v_pf    NUMERIC(12,2) := COALESCE(p_pf, 0);
  v_tds   NUMERIC(12,2) := COALESCE(p_tds, 0);
  v_td    NUMERIC(12,2);
BEGIN
  v_oa := v_ctc - v_basic - v_hra - v_sa;       -- 12.5%, absorbing paise rounding: total = 100% of CTC
  v_td := v_pf + v_tds + COALESCE(v_pt, 0);
  RETURN jsonb_build_object(
    'basic', v_basic, 'hra', v_hra, 'sa', v_sa, 'oa', v_oa, 'total_earnings', v_ctc,
    'pf', v_pf, 'tds', v_tds, 'pt', v_pt, 'total_deductions', v_td, 'net', v_ctc - v_td);
END;
$$;
GRANT EXECUTE ON FUNCTION payroll_professional_tax(text, numeric, date) TO authenticated;
GRANT EXECUTE ON FUNCTION payroll_ctc_breakdown(numeric, text, date, numeric, numeric) TO authenticated;

-- ---- 4. payroll row: breakdown columns + server-side calculation ------------------------
ALTER TABLE employee_payslip_components
  ADD COLUMN IF NOT EXISTS oa          NUMERIC(12,2),
  ADD COLUMN IF NOT EXISTS structure   TEXT,
  ADD COLUMN IF NOT EXISTS monthly_ctc NUMERIC(12,2),
  ADD COLUMN IF NOT EXISTS gender      TEXT;
ALTER TABLE employee_payslip_components DROP CONSTRAINT IF EXISTS chk_payslip_components_structure;
ALTER TABLE employee_payslip_components ADD CONSTRAINT chk_payslip_components_structure CHECK (
  (structure IS NULL OR structure = 'ctc_breakdown')
  AND COALESCE(oa, 0) >= 0
  AND (gender IS NULL OR gender IN ('male', 'female'))
);
COMMENT ON COLUMN employee_payslip_components.structure IS
  '''ctc_breakdown'' (078): amounts calculated from monthly_ctc / gender with the stored PF and TDS. NULL: partner-typed amounts (052) or none.';

-- The salary record in force on the last day of the payroll month - the same
-- rule as salaryRecordAt(who, last day) in index.html.
CREATE OR REPLACE FUNCTION payroll_salary_record(p_org UUID, p_profile UUID, p_month DATE)
RETURNS employee_salary_history LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT s.* FROM employee_salary_history s
   WHERE s.organization_id = p_org AND s.profile_id = p_profile
     AND s.effective_from <= (date_trunc('month', p_month) + interval '1 month' - interval '1 day')::date
   ORDER BY s.effective_from DESC LIMIT 1
$$;
REVOKE ALL ON FUNCTION payroll_salary_record(uuid, uuid, date) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION payslip_components_breakdown()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_rec    employee_salary_history%ROWTYPE;
  v_gender TEXT;
  b        JSONB;
BEGIN
  -- A finalised payroll keeps what was stored when it was finalised (the 064
  -- guard already stops amount changes; this also covers the 078 columns).
  IF TG_OP = 'UPDATE' AND OLD.finalized_at IS NOT NULL AND NEW.finalized_at IS NOT NULL THEN
    NEW.structure := OLD.structure; NEW.oa := OLD.oa;
    NEW.monthly_ctc := OLD.monthly_ctc; NEW.gender := OLD.gender;
    RETURN NEW;
  END IF;

  v_rec := payroll_salary_record(NEW.organization_id, NEW.profile_id, NEW.salary_month);

  IF NEW.structure IS NULL THEN
    -- Partner-typed amounts (052) - not for a month the CTC breakdown applies to.
    IF v_rec.pf IS NOT NULL
       AND num_nonnulls(NEW.basic, NEW.sa, NEW.la, NEW.ca, NEW.hra, NEW.tds, NEW.pf, NEW.pt, NEW.other_deductions) > 0
       AND (TG_OP = 'INSERT'
            OR NEW.basic IS DISTINCT FROM OLD.basic OR NEW.sa IS DISTINCT FROM OLD.sa OR NEW.la IS DISTINCT FROM OLD.la
            OR NEW.ca IS DISTINCT FROM OLD.ca OR NEW.hra IS DISTINCT FROM OLD.hra OR NEW.tds IS DISTINCT FROM OLD.tds
            OR NEW.pf IS DISTINCT FROM OLD.pf OR NEW.pt IS DISTINCT FROM OLD.pt
            OR NEW.other_deductions IS DISTINCT FROM OLD.other_deductions) THEN
      RAISE EXCEPTION 'This month''s salary is calculated from the Monthly CTC - only PF and TDS can be entered.'
        USING ERRCODE = '22023';
    END IF;
    NEW.oa := NULL; NEW.monthly_ctc := NULL; NEW.gender := NULL;
    RETURN NEW;
  END IF;

  -- structure = 'ctc_breakdown': everything except PF / TDS is calculated here.
  IF v_rec.id IS NULL OR v_rec.pf IS NULL THEN
    RAISE EXCEPTION 'No salary record with PF and TDS applies to this month - edit the employee to set them.'
      USING ERRCODE = '22023';
  END IF;
  SELECT p.gender INTO v_gender FROM profiles p WHERE p.id = NEW.profile_id AND p.organization_id = NEW.organization_id;
  IF v_gender IS NULL THEN
    RAISE EXCEPTION 'Set the employee''s gender first - Professional Tax depends on it.' USING ERRCODE = '22023';
  END IF;
  -- PF / TDS: the amounts given for this month, else the salary record's.
  b := payroll_ctc_breakdown(v_rec.monthly_ctc, v_gender, NEW.salary_month,
                             COALESCE(NEW.pf, v_rec.pf), COALESCE(NEW.tds, v_rec.tds));
  NEW.monthly_ctc := v_rec.monthly_ctc;
  NEW.gender      := v_gender;
  NEW.basic := (b->>'basic')::numeric; NEW.hra := (b->>'hra')::numeric;
  NEW.sa    := (b->>'sa')::numeric;    NEW.oa  := (b->>'oa')::numeric;
  NEW.pf    := (b->>'pf')::numeric;    NEW.tds := (b->>'tds')::numeric;
  NEW.pt    := (b->>'pt')::numeric;
  NEW.la := NULL; NEW.ca := NULL; NEW.other_deductions := NULL; NEW.other_deduction_remark := NULL;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION payslip_components_breakdown() FROM PUBLIC, anon, authenticated;
-- Named to run after trg_guard_payslip_components (064): BEFORE triggers fire in name order.
DROP TRIGGER IF EXISTS trg_payslip_components_breakdown ON employee_payslip_components;
CREATE TRIGGER trg_payslip_components_breakdown BEFORE INSERT OR UPDATE ON employee_payslip_components
  FOR EACH ROW EXECUTE FUNCTION payslip_components_breakdown();

-- ---- 5. finalise: store the breakdown (074 body + the structure step) ------------------------
CREATE OR REPLACE FUNCTION finalize_payroll(p_profile UUID, p_month DATE)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_org    UUID := auth_org_id();
  v_me     UUID := auth_profile_id();
  v_month  DATE := date_trunc('month', p_month)::date;
  v_row    employee_payslip_components%ROWTYPE;
  v_ids    UUID[];
  v_total  NUMERIC(12,2);
  v_rec    employee_salary_history%ROWTYPE;
  v_struct TEXT;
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

  -- 078: the CTC breakdown applies when the salary record in force has PF / TDS
  -- and no partner-typed amounts (052) were entered for the month. The trigger
  -- then stores the amounts as they are now.
  v_struct := v_row.structure;
  IF v_struct IS NULL
     AND num_nonnulls(v_row.basic, v_row.sa, v_row.la, v_row.ca, v_row.hra, v_row.tds, v_row.pf, v_row.pt, v_row.other_deductions) = 0 THEN
    v_rec := payroll_salary_record(v_org, p_profile, v_month);
    IF v_rec.pf IS NOT NULL THEN v_struct := 'ctc_breakdown'; END IF;
  END IF;

  SELECT array_agg(id) INTO v_ids FROM (
    SELECT c.id FROM expense_claims c
     WHERE c.organization_id = v_org AND c.profile_id = p_profile
       AND c.status = 'approved' AND c.payslip_id IS NULL
       AND c.claim_month <= to_char(v_month, 'YYYY-MM')
     FOR UPDATE
  ) s;

  -- 074: only the expenses that were approved are reimbursed
  SELECT COALESCE(sum(l.amount), 0) INTO v_total
    FROM expense_claim_lines l WHERE l.claim_id = ANY (COALESCE(v_ids, '{}')) AND l.review_status = 'approved';

  UPDATE expense_claims
     SET status = 'included_in_payroll', payroll_month = v_month, payslip_id = v_row.id,
         included_at = now(), included_by = v_me
   WHERE id = ANY (COALESCE(v_ids, '{}'));

  UPDATE employee_payslip_components
     SET structure = v_struct,
         expense_reimbursement = v_total, finalized_at = now(), finalized_by = v_me,
         updated_at = now(), updated_by = v_me
   WHERE id = v_row.id;

  RETURN jsonb_build_object('payslip_id', v_row.id, 'expense_reimbursement', v_total,
                            'claim_ids', to_jsonb(COALESCE(v_ids, '{}')));
END;
$$;
REVOKE ALL ON FUNCTION finalize_payroll(uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION finalize_payroll(uuid, date) TO authenticated;

COMMIT;
