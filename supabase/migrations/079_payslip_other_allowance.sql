-- ==============================================================================
-- 079: OTHER ALLOWANCE ON PARTNER-TYPED PAYSLIPS
-- ==============================================================================
-- The app's "Enter amounts" payslip (052) now offers the same earnings as the
-- CTC breakdown (078): Basic, HRA, Special Allowance (sa) and Other Allowance
-- (oa). LA and CA are no longer offered; rows that already hold them keep them.
--
-- 078's payslip_components_breakdown() cleared oa on every typed (structure
-- NULL) row, so a typed Other Allowance would be lost. This keeps it, and
-- counts it like the other typed amounts (a month on the CTC breakdown still
-- refuses typed amounts). Everything else is the 078 body, unchanged.
--
-- No row is changed. Re-runnable. Apply after 078 with:
--   supabase db query --linked -f supabase/migrations/079_payslip_other_allowance.sql
-- ==============================================================================

BEGIN;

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
      RAISE EXCEPTION 'This month''s salary is calculated from the Monthly CTC - only PF and TDS can be entered.'
        USING ERRCODE = '22023';
    END IF;
    -- 079: a typed Other Allowance is kept; the breakdown inputs do not apply.
    NEW.monthly_ctc := NULL; NEW.gender := NULL;
    RETURN NEW;
  END IF;

  -- structure = 'ctc_breakdown': everything except PF / TDS is calculated here.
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
  NEW.la := NULL; NEW.ca := NULL; NEW.other_deductions := NULL; NEW.other_deduction_remark := NULL;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION payslip_components_breakdown() FROM PUBLIC, anon, authenticated;

-- A finalised payroll's Other Allowance stays fixed: the first branch above restores it.
COMMENT ON COLUMN employee_payslip_components.oa IS
  'Other Allowance: calculated on a ctc_breakdown row (078), typed by a partner otherwise (079).';

COMMIT;
