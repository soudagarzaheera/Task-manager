-- ==============================================================================
-- 083: ATTENDANCE-BASED MANDATORY TIMESHEETS, SUBMITTED IN DATE ORDER
-- ==============================================================================
-- Rule, for work dates from 2026-12-28 (timesheet_attendance_rule_from()):
--   A timesheet is compulsory for a date only when ALL of these hold:
--     * it is a working day (attendance_day_type() = 'working', 050) - never a
--       Sunday, a declared holiday or an optional Saturday, even when worked;
--     * the employee was present: a punch-in on that date, or a partner's
--       Present / Half Day override (050, 069). An Absent override means not
--       present, whatever was punched - as everywhere else in attendance;
--     * there is no approved full-day leave on it (leave wins, as in 050).
--   An employee cannot submit a date while an earlier compulsory date has no
--   submitted time. Days that are not compulsory are skipped.
--
-- "Submitted" = the date has time that is pending, approved, queried or
-- rejected. A date sent back for correction was submitted, so it does not hold
-- up later dates, and correcting / resubmitting it is never blocked here. A nil
-- week (nil_timesheets) does not stand in for a day the employee was present.
--
-- The check runs once per UPDATE statement, on the state after it. Submitting
-- several dates or the whole week together therefore works as before: the
-- dates in one submission count for each other.
--
-- Only the owner's own draft -> pending / approved is checked. Approver
-- decisions, undo, service / cron writes and existing rows are not affected.
-- Attendance, payroll and leave are only read.
--
-- Depends on 045, 050, 069, 070. Re-runnable. Apply with:
--   supabase db query --linked -f supabase/migrations/083_attendance_based_timesheets.sql
-- ==============================================================================

BEGIN;

-- 1. Effective date -------------------------------------------------------------
CREATE OR REPLACE FUNCTION timesheet_attendance_rule_from()
RETURNS DATE LANGUAGE sql IMMUTABLE AS $$ SELECT DATE '2026-12-28' $$;

-- 2. Compulsory dates of one employee before p_before -----------------------------
CREATE OR REPLACE FUNCTION timesheet_required_dates(p_org UUID, p_profile UUID, p_before DATE)
RETURNS TABLE (work_date DATE, has_time BOOLEAN, submitted BOOLEAN)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  WITH present AS (
    SELECT a.punch_date AS d FROM attendance_punches a
     WHERE a.organization_id = p_org AND a.profile_id = p_profile AND a.punch_type = 'in'
       AND a.punch_date >= timesheet_attendance_rule_from() AND a.punch_date < p_before
       AND NOT EXISTS (SELECT 1 FROM attendance_overrides o
                        WHERE o.organization_id = p_org AND o.profile_id = p_profile
                          AND o.override_date = a.punch_date AND o.status = 'absent')
    UNION
    SELECT o.override_date FROM attendance_overrides o
     WHERE o.organization_id = p_org AND o.profile_id = p_profile AND o.status IN ('present', 'half_day')
       AND o.override_date >= timesheet_attendance_rule_from() AND o.override_date < p_before
  )
  SELECT p.d,
         EXISTS (SELECT 1 FROM timesheet_entries t
                  WHERE t.organization_id = p_org AND t.profile_id = p_profile AND t.entry_date = p.d),
         EXISTS (SELECT 1 FROM timesheet_entries t
                  WHERE t.organization_id = p_org AND t.profile_id = p_profile AND t.entry_date = p.d
                    AND t.status <> 'draft')
    FROM present p
   WHERE attendance_day_type(p_org, p.d) = 'working'
     AND NOT EXISTS (SELECT 1 FROM leaves l
                      WHERE l.organization_id = p_org AND l.profile_id = p_profile
                        AND l.leave_date = p.d AND l.status = 'approved' AND l.duration_part = 'full')
   ORDER BY p.d;
$$;
REVOKE ALL ON FUNCTION timesheet_required_dates(UUID, UUID, DATE) FROM PUBLIC, anon, authenticated;

-- What the app reads: the caller's own compulsory dates that are not submitted.
CREATE OR REPLACE FUNCTION my_timesheet_due_dates(p_before DATE)
RETURNS TABLE (work_date DATE, has_time BOOLEAN)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT r.work_date, r.has_time
    FROM timesheet_required_dates(auth_org_id(), auth_profile_id(), p_before) r
   WHERE NOT r.submitted ORDER BY r.work_date;
$$;
REVOKE ALL ON FUNCTION my_timesheet_due_dates(DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION my_timesheet_due_dates(DATE) TO authenticated;

-- 3. Date order on submission ------------------------------------------------------
CREATE OR REPLACE FUNCTION enforce_timesheet_submission_order()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_me      UUID := auth_profile_id();
  v_org     UUID := auth_org_id();
  v_dates   DATE[];
  v_missing DATE;
  v_date    DATE;
BEGIN
  IF v_me IS NULL THEN RETURN NULL; END IF;           -- service role / cron

  -- Dates submitted for the first time by this statement. A date that already
  -- had submitted time (e.g. time added while correcting a query) is not new.
  SELECT array_agg(DISTINCT n.entry_date) INTO v_dates
    FROM new_rows n JOIN old_rows o ON o.id = n.id
   WHERE n.profile_id = v_me AND n.organization_id = v_org
     AND o.status = 'draft' AND n.status IN ('pending', 'approved')
     AND n.entry_date >= timesheet_attendance_rule_from()
     AND NOT EXISTS (
           SELECT 1 FROM timesheet_entries t
            WHERE t.organization_id = v_org AND t.profile_id = v_me AND t.entry_date = n.entry_date
              AND t.status <> 'draft'
              AND NOT EXISTS (SELECT 1 FROM old_rows o2 WHERE o2.id = t.id AND o2.status = 'draft'));
  IF v_dates IS NULL THEN RETURN NULL; END IF;

  SELECT min(r.work_date) INTO v_missing
    FROM timesheet_required_dates(v_org, v_me, (SELECT max(d) FROM unnest(v_dates) d)) r
   WHERE NOT r.submitted;
  IF v_missing IS NULL THEN RETURN NULL; END IF;

  SELECT min(d) INTO v_date FROM unnest(v_dates) d WHERE d > v_missing;
  RAISE EXCEPTION 'Please complete your timesheet for % before submitting %''s timesheet.',
    to_char(v_missing, 'FMDD FMMonth'), to_char(v_date, 'FMDD FMMonth') USING ERRCODE = '23514';
END;
$$;
REVOKE ALL ON FUNCTION enforce_timesheet_submission_order() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_timesheet_submission_order ON timesheet_entries;
CREATE TRIGGER trg_timesheet_submission_order AFTER UPDATE ON timesheet_entries
  REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
  FOR EACH STATEMENT EXECUTE FUNCTION enforce_timesheet_submission_order();

COMMIT;
