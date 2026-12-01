-- ==============================================================================
-- 069: HALF DAY AS AN ATTENDANCE OVERRIDE STATUS
-- ==============================================================================
-- Inspected first:
--   * attendance_overrides (050): one row per employee per date
--     (uq_attendance_override_day), status 'present' | 'absent', written only by
--     apply_attendance_override() (Partner only, dry run + all-or-nothing write,
--     attendance_override_history audit, same advisory lock as punches).
--   * There is no stored attendance status or server-side payroll: Present /
--     Absent / leave and salary are calculated in index.html
--     (attendanceDayStatusOf(), salaryCalculation()). Server functions that read
--     an override: attendance_day_complete() (Earned Leave for a worked
--     Saturday / holiday) - it treats only 'present' as a complete day.
--
-- Changes:
--   1. attendance_overrides.status also allows 'half_day' (no in/out times,
--      like 'absent' - the existing chk_att_override_times already says so).
--   2. apply_attendance_override() accepts p_action = 'half_day'. A half day is
--      only for a working day: on a holiday / Sunday / Saturday it is skipped
--      ('half_day_off_day'), even with "include off days". So
--      attendance_day_complete() / Earned Leave need no change: a half day is
--      never on a day that earns Earned Leave.
--      Everything else is unchanged: partner only, no future dates, approved
--      leave never overridden, one row per employee per day (INSERT ... ON
--      CONFLICT DO UPDATE - changing Present/Absent <-> Half Day updates the
--      same row), history row 'override_half_day', 'clear' removes it.
--   App: Half Day = 0.5 day present and one half-day loss of pay
--   (0.5 x CTC/30), the existing half-day payroll rule; never absent, never leave.
--
-- No existing row is changed. Re-runnable. Apply with:
--   supabase db query --linked -f supabase/migrations/069_attendance_half_day_override.sql
-- ==============================================================================

BEGIN;

-- 1. status ----------------------------------------------------------------------
ALTER TABLE attendance_overrides DROP CONSTRAINT IF EXISTS chk_att_override_status;
ALTER TABLE attendance_overrides ADD CONSTRAINT chk_att_override_status
  CHECK (status IN ('present', 'absent', 'half_day'));

-- 2. write path (050 body; only the action list and the half-day skip differ) ------
CREATE OR REPLACE FUNCTION apply_attendance_override(
  p_profile_ids      UUID[],
  p_dates            DATE[],
  p_action           TEXT,
  p_reason           TEXT DEFAULT NULL,
  p_in_time          TIME DEFAULT NULL,
  p_out_time         TIME DEFAULT NULL,
  p_include_off_days BOOLEAN DEFAULT false,
  p_dry_run          BOOLEAN DEFAULT true)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_org       UUID := auth_org_id();
  v_me        UUID := auth_profile_id();
  v_reason    TEXT := NULLIF(btrim(COALESCE(p_reason, '')), '');
  v_today     DATE;
  v_profiles  UUID[];
  v_dates     DATE[];
  v_cells     INT;
  v_op        TEXT;
  v_batch     UUID := gen_random_uuid();
  v_pid       UUID;
  v_date      DATE;
  v_prof      RECORD;
  v_type      TEXT;
  v_exc       BOOLEAN;
  v_ex        attendance_overrides%ROWTYPE;
  v_has_ex    BOOLEAN;
  v_original  TEXT;
  v_new       TEXT;
  v_outcome   TEXT;
  v_skip      TEXT;
  v_touched   BOOLEAN;
  v_in        TIME;
  v_out       TIME;
  v_rows      JSONB[] := '{}';
  v_created   INT := 0;
  v_updated   INT := 0;
  v_cleared   INT := 0;
  v_unchanged INT := 0;
  v_skipped   INT := 0;
  v_affected  INT := 0;
BEGIN
  IF v_org IS NULL OR v_me IS NULL OR auth_rank() < 90 THEN
    RAISE EXCEPTION 'Only partners can override attendance.' USING ERRCODE = '42501';
  END IF;
  IF p_action IS NULL OR p_action NOT IN ('present', 'absent', 'half_day', 'clear') THEN
    RAISE EXCEPTION 'Unknown attendance override action.' USING ERRCODE = '22023';
  END IF;
  IF char_length(v_reason) > 500 THEN
    RAISE EXCEPTION 'The reason can be at most 500 characters.' USING ERRCODE = '22023';
  END IF;
  IF p_action <> 'present' AND (p_in_time IS NOT NULL OR p_out_time IS NOT NULL) THEN
    RAISE EXCEPTION 'Timings can only be entered when marking Present.' USING ERRCODE = '22023';
  END IF;
  IF p_in_time IS NOT NULL AND p_out_time IS NOT NULL AND p_out_time <= p_in_time THEN
    RAISE EXCEPTION 'The out time must be after the in time.' USING ERRCODE = '22023';
  END IF;

  SELECT array_agg(DISTINCT x) INTO v_profiles FROM unnest(p_profile_ids) AS x WHERE x IS NOT NULL;
  SELECT array_agg(DISTINCT d ORDER BY d) INTO v_dates FROM unnest(p_dates) AS d WHERE d IS NOT NULL;
  IF v_profiles IS NULL OR v_dates IS NULL THEN
    RAISE EXCEPTION 'Select at least one employee and one date.' USING ERRCODE = '22023';
  END IF;
  v_cells := cardinality(v_profiles) * cardinality(v_dates);
  IF cardinality(v_dates) > 366 OR v_cells > 10000 THEN
    RAISE EXCEPTION 'Too many records in one operation (% employees x % dates). Split it into smaller batches.',
      cardinality(v_profiles), cardinality(v_dates) USING ERRCODE = '22023';
  END IF;
  v_op := CASE WHEN v_cells = 1 THEN 'individual' ELSE 'bulk' END;
  v_today := org_today(v_org);

  FOREACH v_pid IN ARRAY v_profiles LOOP
    SELECT p.id, p.joining_date, p.exit_date, p.deleted_at INTO v_prof
    FROM profiles p WHERE p.id = v_pid AND p.organization_id = v_org;
    IF NOT FOUND OR NOT auth_profile_visible(v_pid) THEN
      RAISE EXCEPTION 'Employee % is not in your organization.', v_pid USING ERRCODE = '42501';
    END IF;
    v_touched := false;

    FOREACH v_date IN ARRAY v_dates LOOP
      IF NOT p_dry_run THEN
        -- Same lock as trg_validate_attendance_site_punch: serialises with punches.
        PERFORM pg_advisory_xact_lock(hashtext('attendance:' || v_pid::text || ':' || v_date::text));
      END IF;
      v_type := attendance_day_type(v_org, v_date);
      v_exc := v_type <> 'working';
      SELECT * INTO v_ex FROM attendance_overrides o
      WHERE o.organization_id = v_org AND o.profile_id = v_pid AND o.override_date = v_date;
      v_has_ex := FOUND;
      v_original := CASE WHEN v_has_ex THEN 'override_' || v_ex.status
                         ELSE attendance_base_status(v_org, v_pid, v_date) END;

      v_skip := CASE
        WHEN v_date > v_today THEN 'future_date'
        WHEN v_prof.deleted_at IS NOT NULL
          OR (v_prof.joining_date IS NOT NULL AND v_date < v_prof.joining_date)
          OR (v_prof.exit_date IS NOT NULL AND v_date > v_prof.exit_date) THEN 'not_employed'
        WHEN p_action <> 'clear' AND EXISTS (
               SELECT 1 FROM leaves l WHERE l.organization_id = v_org AND l.profile_id = v_pid
                 AND l.leave_date = v_date AND l.status = 'approved') THEN 'approved_leave'
        -- 069: a half day only exists on a working day (holidays, Sundays and
        -- Saturdays are paid anyway and earn Earned Leave only for a full day).
        WHEN p_action = 'half_day' AND v_exc THEN 'half_day_off_day'
        WHEN p_action <> 'clear' AND v_exc AND NOT COALESCE(p_include_off_days, false) THEN 'off_day'
        ELSE NULL END;

      IF v_skip IS NOT NULL THEN
        v_outcome := 'skip'; v_new := v_original; v_skipped := v_skipped + 1;
      ELSIF p_action = 'clear' THEN
        IF v_has_ex THEN
          v_outcome := 'clear'; v_new := attendance_base_status(v_org, v_pid, v_date); v_cleared := v_cleared + 1;
        ELSE
          v_outcome := 'unchanged'; v_new := v_original; v_unchanged := v_unchanged + 1;
        END IF;
      ELSE
        v_new := 'override_' || p_action;
        -- Present: a blank time keeps the one already entered for that day.
        v_in := CASE WHEN p_action = 'present' THEN
                  COALESCE(p_in_time, CASE WHEN v_has_ex AND v_ex.status = 'present' THEN v_ex.in_time END) END;
        v_out := CASE WHEN p_action = 'present' THEN
                  COALESCE(p_out_time, CASE WHEN v_has_ex AND v_ex.status = 'present' THEN v_ex.out_time END) END;
        IF v_in IS NOT NULL AND v_out IS NOT NULL AND v_out <= v_in THEN
          RAISE EXCEPTION 'For % on %, the out time (%) would be before the in time (%) already entered. Enter both times.',
            (SELECT full_name FROM profiles WHERE id = v_pid), v_date, v_out, v_in USING ERRCODE = '22023';
        END IF;
        IF v_has_ex AND v_ex.status = p_action
           AND v_ex.in_time IS NOT DISTINCT FROM v_in AND v_ex.out_time IS NOT DISTINCT FROM v_out THEN
          v_outcome := 'unchanged'; v_unchanged := v_unchanged + 1;
        ELSIF v_has_ex THEN
          v_outcome := 'update'; v_updated := v_updated + 1;
        ELSE
          v_outcome := 'create'; v_created := v_created + 1;
        END IF;
      END IF;

      IF v_outcome IN ('create', 'update', 'clear') THEN
        v_touched := true;
        IF NOT p_dry_run THEN
          IF v_outcome = 'clear' THEN
            DELETE FROM attendance_overrides WHERE id = v_ex.id;
          ELSE
            INSERT INTO attendance_overrides
              (organization_id, profile_id, override_date, status, in_time, out_time, reason,
               day_type, is_exceptional, batch_id, created_by, updated_by)
            VALUES (v_org, v_pid, v_date, p_action, v_in, v_out, v_reason,
                    v_type, v_exc, v_batch, v_me, v_me)
            ON CONFLICT (organization_id, profile_id, override_date) DO UPDATE
              SET status = EXCLUDED.status, in_time = EXCLUDED.in_time, out_time = EXCLUDED.out_time,
                  reason = EXCLUDED.reason, day_type = EXCLUDED.day_type,
                  is_exceptional = EXCLUDED.is_exceptional, batch_id = EXCLUDED.batch_id,
                  updated_by = EXCLUDED.updated_by, updated_at = now();
          END IF;
          INSERT INTO attendance_override_history
            (organization_id, profile_id, override_date, action, original_status, new_status,
             in_time, out_time, reason, day_type, is_exceptional, operation_type, batch_id, performed_by)
          VALUES (v_org, v_pid, v_date, CASE WHEN v_outcome = 'clear' THEN 'clear' ELSE 'set' END,
                  v_original, v_new,
                  CASE WHEN v_outcome = 'clear' THEN NULL ELSE v_in END,
                  CASE WHEN v_outcome = 'clear' THEN NULL ELSE v_out END,
                  v_reason, v_type, v_exc, v_op, v_batch, v_me);
          PERFORM sync_override_el_credit(v_org, v_pid, v_date);
        END IF;
      END IF;

      v_rows := array_append(v_rows, jsonb_build_object(
        'profile_id', v_pid, 'date', v_date, 'day_type', v_type, 'exceptional', v_exc,
        'original_status', v_original, 'new_status', v_new, 'outcome', v_outcome, 'skip_reason', v_skip));
    END LOOP;

    IF v_touched THEN v_affected := v_affected + 1; END IF;
  END LOOP;

  RETURN jsonb_build_object(
    'dry_run', p_dry_run,
    'batch_id', CASE WHEN p_dry_run THEN NULL ELSE v_batch END,
    'operation_type', v_op, 'action', p_action,
    'employees', cardinality(v_profiles), 'dates', cardinality(v_dates),
    'affected_employees', v_affected,
    'created', v_created, 'updated', v_updated, 'cleared', v_cleared,
    'unchanged', v_unchanged, 'skipped', v_skipped,
    'rows', to_jsonb(v_rows));
END;
$$;

REVOKE ALL ON FUNCTION apply_attendance_override(UUID[], DATE[], TEXT, TEXT, TIME, TIME, BOOLEAN, BOOLEAN)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION apply_attendance_override(UUID[], DATE[], TEXT, TEXT, TIME, TIME, BOOLEAN, BOOLEAN)
  TO authenticated;

COMMIT;
