-- ==============================================================================
-- 080: AN OVERRIDDEN SATURDAY NEVER EARNS EARNED LEAVE
-- ==============================================================================
-- Inspected first:
--   * attendance_day_complete() (050) decides whether a day was fully worked
--     for Earned Leave: a partner's override wins (Present = complete), else
--     punch-in AND punch-out. Every Earned Leave path goes through it - the
--     punch-out credit (045), holiday reconciliation (049) and override sync
--     (sync_override_el_credit, 050) - and nothing else uses it.
--   * extra_work_day_reason() (059): holidays earn EL; of the Saturdays only
--     the 2nd and 4th do.
--   * The app now always lets a partner override holidays and Saturdays.
--
-- Rule: a Saturday that has an attendance override is never counted for Earned
-- Leave, whatever the override says (Present or Absent) and whatever was
-- punched. A declared holiday that falls on a Saturday follows the holiday
-- rules (an override Present still earns EL there). Weekdays, Sundays,
-- holidays and Saturdays WITHOUT an override are unchanged. The override still
-- counts for attendance and salary as before (Present = worked).
--
-- Correction of credits already given: removes ONLY earned_leave_transactions
-- rows dated on a non-holiday Saturday (from optional_days_rule_from()) that
-- has an override for that employee. Each removal is written to audit_logs
-- ('earned_leave_removed', full old row kept). Nothing else is written.
--
-- To preview what the correction will remove, run this first:
--   SELECT e.profile_id, p.full_name, e.worked_date, e.source_type
--   FROM earned_leave_transactions e JOIN profiles p ON p.id = e.profile_id
--   WHERE e.worked_date >= optional_days_rule_from() AND EXTRACT(ISODOW FROM e.worked_date) = 6
--     AND EXISTS (SELECT 1 FROM attendance_overrides o WHERE o.organization_id = e.organization_id
--                 AND o.profile_id = e.profile_id AND o.override_date = e.worked_date)
--     AND NOT EXISTS (SELECT 1 FROM holidays h WHERE h.organization_id = e.organization_id AND h.holiday_date = e.worked_date)
--   ORDER BY e.worked_date, p.full_name;
--
-- Re-runnable. Apply with:
--   supabase db query --linked -f supabase/migrations/080_no_earned_leave_for_overridden_saturdays.sql
-- ==============================================================================

BEGIN;

-- 1. A day complete for Earned Leave (050 body + the Saturday override rule) --------
CREATE OR REPLACE FUNCTION attendance_day_complete(p_org UUID, p_profile UUID, p_date DATE)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT CASE
    -- 080: an overridden Saturday (not a declared holiday) never earns EL
    WHEN EXTRACT(ISODOW FROM p_date) = 6
     AND EXISTS (SELECT 1 FROM attendance_overrides o
                 WHERE o.organization_id = p_org AND o.profile_id = p_profile AND o.override_date = p_date)
     AND NOT EXISTS (SELECT 1 FROM holidays h WHERE h.organization_id = p_org AND h.holiday_date = p_date)
      THEN false
    ELSE COALESCE(
      (SELECT o.status = 'present' FROM attendance_overrides o
       WHERE o.organization_id = p_org AND o.profile_id = p_profile AND o.override_date = p_date),
      attendance_punches_complete(p_org, p_profile, p_date))
  END;
$$;
REVOKE ALL ON FUNCTION attendance_day_complete(UUID, UUID, DATE) FROM PUBLIC, anon, authenticated;

-- 2. Remove credits already given for overridden Saturdays ---------------------------
WITH removed AS (
  DELETE FROM earned_leave_transactions e
  WHERE e.worked_date >= optional_days_rule_from()
    AND EXTRACT(ISODOW FROM e.worked_date) = 6
    AND EXISTS (SELECT 1 FROM attendance_overrides o
                WHERE o.organization_id = e.organization_id AND o.profile_id = e.profile_id AND o.override_date = e.worked_date)
    AND NOT EXISTS (SELECT 1 FROM holidays h WHERE h.organization_id = e.organization_id AND h.holiday_date = e.worked_date)
  RETURNING e.*
)
INSERT INTO audit_logs (organization_id, actor_profile_id, action, entity_type, entity_id, old_values)
SELECT r.organization_id, NULL, 'earned_leave_removed', 'earned_leave_transactions', r.id::text,
       to_jsonb(r) || jsonb_build_object('note', '080: an overridden Saturday does not earn Earned Leave')
FROM removed r;

COMMIT;
