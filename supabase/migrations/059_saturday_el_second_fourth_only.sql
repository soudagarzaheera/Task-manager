-- ==============================================================================
-- 059: SATURDAY EARNED LEAVE - 2ND AND 4TH SATURDAYS ONLY
-- ==============================================================================
-- Bug: 045's extra_work_day_reason() returned 'saturday_worked' for EVERY
-- Saturday from optional_days_rule_from() (2026-11-01), so working the 1st,
-- 3rd or 5th Saturday also credited 1 Earned Leave.
--
-- Rule now: a Saturday earns EL only when it is the 2nd or 4th Saturday of
-- its month (day 8-14 or 22-28). Everything else is unchanged:
--   * eligibility is still a COMPLETE day - punch-in AND punch-out, or a
--     partner's Present override (attendance_day_complete, 045/050). A
--     punch-in alone never earned EL and still doesn't; timesheets never
--     earned EL from 045 on and still don't;
--   * declared holidays still earn EL on any weekday or Saturday
--     ('holiday_worked' - holiday rules unchanged);
--   * Sundays never earn EL (unchanged);
--   * dates before 2026-11-01 keep their old rules (not touched);
--   * Saturday punching is unchanged - every Saturday may still be punched
--     and is still an optional day (not working is never an absence).
--
-- Every path that credits EL goes through extra_work_day_reason(), so this
-- one change applies to all of them: the punch-out trigger (045), partner
-- attendance overrides (050) and holiday add/move/delete reconciliation (049).
--
-- Correction of credits already given: removes ONLY earned_leave_transactions
-- rows dated on a 1st/3rd/5th Saturday from 2026-11-01 that are not a
-- declared holiday (i.e. rows extra_work_day_reason() no longer supports).
-- Each removal is written to audit_logs ('earned_leave_removed', full old row
-- kept in old_values). 2nd/4th Saturday and holiday credits are kept. No
-- attendance punches, overrides, leave requests, timesheets or other leave
-- balances are written.
--
-- To preview what the correction will remove, run this first:
--   SELECT e.organization_id, e.profile_id, p.full_name, e.worked_date, e.reason
--   FROM earned_leave_transactions e JOIN profiles p ON p.id = e.profile_id
--   WHERE e.worked_date >= optional_days_rule_from()
--     AND EXTRACT(ISODOW FROM e.worked_date) = 6
--     AND ((EXTRACT(DAY FROM e.worked_date)::INT - 1) / 7 + 1) NOT IN (2, 4)
--     AND NOT EXISTS (SELECT 1 FROM holidays h
--                     WHERE h.organization_id = e.organization_id AND h.holiday_date = e.worked_date)
--   ORDER BY e.worked_date, p.full_name;
--
-- Re-runnable. Apply with: supabase db query --linked -f <this file>
-- ==============================================================================

-- 1. Which Saturday of its month (1-5) --------------------------------------------
CREATE OR REPLACE FUNCTION saturday_ordinal(p_date DATE)
RETURNS INTEGER
LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN EXTRACT(ISODOW FROM p_date) = 6
              THEN (EXTRACT(DAY FROM p_date)::INT - 1) / 7 + 1 END;
$$;

-- 2. The classifier: same as 045, but only 2nd/4th Saturdays earn ---------------
-- 'holiday_worked' / 'saturday_worked' when working p_date earns EL, else NULL.
CREATE OR REPLACE FUNCTION extra_work_day_reason(p_org UUID, p_date DATE)
RETURNS TEXT
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT CASE
    WHEN p_date IS NULL OR p_date < optional_days_rule_from() THEN NULL
    WHEN EXTRACT(ISODOW FROM p_date) = 7 THEN NULL                       -- Sunday: weekly off, never credited
    WHEN EXISTS (SELECT 1 FROM holidays h
                 WHERE h.organization_id = p_org AND h.holiday_date = p_date) THEN 'holiday_worked'
    WHEN saturday_ordinal(p_date) IN (2, 4) THEN 'saturday_worked'       -- 059: 2nd / 4th Saturday only
    ELSE NULL                                                            -- 1st / 3rd / 5th Saturday, weekdays
  END;
$$;

REVOKE ALL ON FUNCTION saturday_ordinal(DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION saturday_ordinal(DATE) TO authenticated;
REVOKE ALL ON FUNCTION extra_work_day_reason(UUID, DATE) FROM PUBLIC, anon, authenticated;

-- 3. Remove credits already given for 1st / 3rd / 5th Saturdays -------------------
WITH removed AS (
  DELETE FROM earned_leave_transactions e
  WHERE e.worked_date >= optional_days_rule_from()
    AND EXTRACT(ISODOW FROM e.worked_date) = 6
    AND extra_work_day_reason(e.organization_id, e.worked_date) IS NULL
  RETURNING e.*
)
INSERT INTO audit_logs (organization_id, actor_profile_id, action, entity_type, entity_id, old_values)
SELECT r.organization_id, NULL, 'earned_leave_removed', 'earned_leave_transactions', r.id::text,
       to_jsonb(r) || jsonb_build_object('note', '059: only the 2nd and 4th Saturday earn Earned Leave')
FROM removed r;
