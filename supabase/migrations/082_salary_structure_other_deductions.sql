-- ==============================================================================
-- 082: OTHER DEDUCTIONS (WITH A REMARK) ON THE SALARY STRUCTURE
-- ==============================================================================
-- The Salary structure dialog (078) took only PF and TDS. It now also takes an
-- Other Deductions amount and a remark explaining it. When the amount is more
-- than 0 the remark is required and is printed on the payslip.
--
-- 1. employee_salary_history.other_deductions / other_deduction_remark: the
--    standing monthly amount, saved with PF / TDS. NULL (every record from
--    before 082) counts as 0.
-- 2. payslip_components_breakdown() (079 body): a CTC-breakdown payroll row
--    used to clear other_deductions / other_deduction_remark. It now keeps the
--    amount given for that month (Salary screen -> This month's deductions),
--    else takes the salary record's, with its remark - the same rule as PF /
--    TDS. employee_payslip_components already has both columns and their check
--    (052: an amount above 0 needs a non-blank remark of at most 500 chars).
--    payroll_ctc_breakdown() is unchanged: the app adds Other Deductions to
--    Total Deductions (PF + TDS + PT + Other).
-- 3. A finalised payroll keeps what was stored (064 guard + 078 first branch):
--    a later change to the structure's Other Deductions never alters it.
--
-- No existing row is changed. Re-runnable. Apply after 081 with:
--   supabase db query --linked -f supabase/migrations/082_salary_structure_other_deductions.sql
-- ==============================================================================

BEGIN;

-- ---- 1. the salary record ------------------------------------------------------
ALTER TABLE employee_salary_history
  ADD COLUMN IF NOT EXISTS other_deductions       NUMERIC(12,2),
  ADD COLUMN IF NOT EXISTS other_deduction_remark TEXT;
ALTER TABLE employee_salary_history DROP CONSTRAINT IF EXISTS chk_salary_other_deductions;
ALTER TABLE employee_salary_history ADD CONSTRAINT chk_salary_other_deductions CHECK (
  COALESCE(other_deductions, 0) >= 0
  AND (COALESCE(other_deductions, 0) = 0 OR length(btrim(COALESCE(other_deduction_remark, ''))) > 0)
  AND (other_deduction_remark IS NULL OR length(other_deduction_remark) <= 500)
);
COMMENT ON COLUMN employee_salary_history.other_deductions IS
  'Monthly Other Deductions on the CTC breakdown, entered by hand (082). NULL = 0.';
COMMENT ON COLUMN employee_salary_history.other_deduction_remark IS
  'Why Other Deductions is deducted (082). Required when other_deductions > 0; printed on the payslip.';

-- ---- 2. payroll row: keep / fill Other Deductions on a CTC-breakdown row ---------
CREATE OR REPLACE FUNCTION payslip_components_breakdown()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_rec    employee_salary_history%ROWTYPE;
  v_gender TEXT;
  b        JSONB;
BEGIN
  -- A finalised payroll keeps what was stored when it was finalised.
  IF TG_OP = 'UPDATE' AND OLD.finalized_at IS NOT NULL AND NEW.finalized_at IS NOT NULL THEN
    NEW.structure := OLD.structure; NEW.oa := OLD.oa;
    NEW.monthly_ctc := OLD.monthly_ctc; NEW.gender := OLD.gender;
    RETURN NEW;
  END IF;

  v_rec := payroll_salary_record(NEW.organization_id, NEW.profile_id, NEW.salary_month);

  IF NEW.structure IS NULL THEN
    -- Partner-typed amounts (052) - not for a month the CTC breakdown applies to.
    IF v_rec.pf IS NOT NULL
       AND num_nonnulls(NEW.basic, NEW.sa, NEW.la, NEW.ca, NEW.hra, NEW.oa, NEW.tds, NEW.pf, NEW.pt, NEW.other_deductions) > 0
       AND (TG_OP = 'INSERT'
            OR NEW.basic IS DISTINCT FROM OLD.basic OR NEW.sa IS DISTINCT FROM OLD.sa OR NEW.la IS DISTINCT FROM OLD.la
            OR NEW.ca IS DISTINCT FROM OLD.ca OR NEW.hra IS DISTINCT FROM OLD.hra OR NEW.oa IS DISTINCT FROM OLD.oa
            OR NEW.tds IS DISTINCT FROM OLD.tds OR NEW.pf IS DISTINCT FROM OLD.pf OR NEW.pt IS DISTINCT FROM OLD.pt
            OR NEW.other_deductions IS DISTINCT FROM OLD.other_deductions) THEN
      RAISE EXCEPTION 'This month''s salary is calculated from the Monthly CTC - only PF, TDS and Other Deductions can be entered.'
        USING ERRCODE = '22023';
    END IF;
    NEW.monthly_ctc := NULL; NEW.gender := NULL;
    RETURN NEW;
  END IF;

  -- structure = 'ctc_breakdown': everything except PF / TDS / Other Deductions is calculated here.
  IF v_rec.id IS NULL OR v_rec.pf IS NULL THEN
    RAISE EXCEPTION 'No salary record with PF and TDS applies to this month - set the salary structure first.'
      USING ERRCODE = '22023';
  END IF;
  SELECT p.gender INTO v_gender FROM profiles p WHERE p.id = NEW.profile_id AND p.organization_id = NEW.organization_id;
  IF v_gender IS NULL THEN
    RAISE EXCEPTION 'Set the employee''s gender first - Professional Tax depends on it.' USING ERRCODE = '22023';
  END IF;
  b := payroll_ctc_breakdown(v_rec.monthly_ctc, v_gender, NEW.salary_month,
                             COALESCE(NEW.pf, v_rec.pf), COALESCE(NEW.tds, v_rec.tds));
  NEW.monthly_ctc := v_rec.monthly_ctc;
  NEW.gender      := v_gender;
  NEW.basic := (b->>'basic')::numeric; NEW.hra := (b->>'hra')::numeric;
  NEW.sa    := (b->>'sa')::numeric;    NEW.oa  := (b->>'oa')::numeric;
  NEW.pf    := (b->>'pf')::numeric;    NEW.tds := (b->>'tds')::numeric;
  NEW.pt    := (b->>'pt')::numeric;
  NEW.la := NULL; NEW.ca := NULL;
  -- 082: Other Deductions - this month's when given, else the salary record's (with its remark).
  IF NEW.other_deductions IS NULL THEN
    NEW.other_deductions := COALESCE(v_rec.other_deductions, 0);
    NEW.other_deduction_remark := v_rec.other_deduction_remark;
  END IF;
  IF NEW.other_deductions = 0 THEN NEW.other_deduction_remark := NULL; END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION payslip_components_breakdown() FROM PUBLIC, anon, authenticated;

COMMIT;
