-- ==============================================================================
-- 066: LEAVE CANCELLATION (PENDING OR APPROVED) AND SAFE PARTNER / AM DECISIONS
-- ==============================================================================
-- Inspected first:
--   * leaves (001/007): one row per day, grouped by request_id; status already
--     allows 'cancelled'. leaves_update (056) lets the owner write only
--     status = 'cancelled', and approvers (approval_can_decide) decide.
--   * Partners already SEE and DECIDE every non-partner's leave in the
--     database: approval_can_view() / approval_can_decide() (056) are true for
--     auth_rank() >= 90 regardless of reporting line. Nothing to widen here -
--     the app adds a consolidated Partner dashboard on top of it.
--   * Balances are never stored except Balanced Leave: every balance, attendance
--     and salary figure counts only status = 'approved' rows, and
--     bl_sync_leave() (050) posts a 'leave_restore' when an approved BL row
--     changes status. So cancelling an approved leave returns the balance
--     automatically - no balance code is touched.
--   * approval_events_leaves_update() (056) already records 'cancelled' with the
--     actor and time - that is the cancellation audit trail.
--
-- Changes:
--   1. guard_leave_decision() (056) is tightened:
--        * owner: may cancel a PENDING or APPROVED request only while it has not
--          started (first day of the request after today, India time); nothing
--          else about the row may change.
--        * approver (AM / Manager above the employee, or any Partner): may only
--          move a PENDING request to approved / rejected, in their own name. A
--          request someone else already decided can no longer be overwritten,
--          so an AM and a Partner can never both act on it (the second update
--          finds no pending row / is refused) and no balance is deducted twice.
--        * leave date, type, duration, request and employee are fixed.
--   2. (Re-applying after a cancellation: see 067.)
--
-- Re-runnable. Apply with:
--   supabase db query --linked -f supabase/migrations/066_leave_cancellation_and_partner_approval.sql
-- ==============================================================================

BEGIN;

-- ---- 1. guard ------------------------------------------------------------------
CREATE OR REPLACE FUNCTION guard_leave_decision()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
DECLARE
  v_me    UUID := auth_profile_id();
  v_today DATE := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_start DATE;
  v_decision_changed BOOLEAN;
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') THEN RETURN NEW; END IF;
  IF NEW.profile_id IS DISTINCT FROM OLD.profile_id OR NEW.organization_id IS DISTINCT FROM OLD.organization_id
     OR NEW.request_id IS DISTINCT FROM OLD.request_id OR NEW.leave_date IS DISTINCT FROM OLD.leave_date
     OR NEW.leave_type IS DISTINCT FROM OLD.leave_type OR NEW.duration_part IS DISTINCT FROM OLD.duration_part THEN
    RAISE EXCEPTION 'That change to a leave request is not allowed.' USING ERRCODE = '42501';
  END IF;
  v_decision_changed := NEW.approved_by IS DISTINCT FROM OLD.approved_by
                     OR NEW.approved_at IS DISTINCT FROM OLD.approved_at
                     OR NEW.rejection_reason IS DISTINCT FROM OLD.rejection_reason;

  -- Owner: cancel only, before the leave starts.
  IF OLD.profile_id = v_me THEN
    IF v_decision_changed THEN
      RAISE EXCEPTION 'You cannot record a decision on your own leave.' USING ERRCODE = '42501';
    END IF;
    IF NEW.status IS DISTINCT FROM OLD.status THEN
      IF NEW.status <> 'cancelled' OR OLD.status NOT IN ('pending', 'approved') THEN
        RAISE EXCEPTION 'Only a pending or approved leave can be cancelled.' USING ERRCODE = '42501';
      END IF;
      SELECT min(l.leave_date) INTO v_start FROM leaves l
       WHERE l.request_id = OLD.request_id AND l.profile_id = OLD.profile_id;
      IF COALESCE(v_start, OLD.leave_date) <= v_today THEN
        RAISE EXCEPTION 'This leave has already started - it can no longer be cancelled.' USING ERRCODE = '42501';
      END IF;
    END IF;
    RETURN NEW;
  END IF;

  -- Approver: AM / Manager above the employee, or a Partner (approval_can_decide).
  IF NOT approval_can_decide(OLD.profile_id) THEN
    RAISE EXCEPTION 'You cannot decide this leave request.' USING ERRCODE = '42501';
  END IF;
  IF NEW.status IS DISTINCT FROM OLD.status THEN
    IF OLD.status <> 'pending' OR NEW.status NOT IN ('approved', 'rejected') THEN
      RAISE EXCEPTION 'This leave request is already %; refresh to see the latest status.', OLD.status
        USING ERRCODE = '42501';
    END IF;
    IF NEW.approved_by IS DISTINCT FROM v_me THEN
      RAISE EXCEPTION 'A leave decision must be recorded in your own name.' USING ERRCODE = '42501';
    END IF;
  ELSIF v_decision_changed THEN
    RAISE EXCEPTION 'A recorded leave decision cannot be changed.' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION guard_leave_decision() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_guard_leave_decision ON leaves;
CREATE TRIGGER trg_guard_leave_decision BEFORE UPDATE ON leaves
  FOR EACH ROW EXECUTE FUNCTION guard_leave_decision();

-- (One ACTIVE leave per person per day - so cancelled / rejected dates can be
-- applied for again - is in 067_leave_reapply_after_cancel.sql.)

COMMIT;
