-- ==============================================================================
-- 070: TIMESHEET LINE-ITEM REVIEW AND ENTIRE-TIMESHEET APPROVE / REJECT
-- ==============================================================================
-- Inspected first:
--   * timesheet_entries (001) is the line-item table: draft | pending |
--     approved | queried, query_reason, decided_by / decided_at (036).
--     A "timesheet" in the app is one employee's WEEK (the approver card);
--     submission locks per date (055), queries run per date in rounds with
--     snapshots (057, timesheet_day_queries).
--   * Who decides: guard_timesheet_entry -> timesheet_can_decide ->
--     approval_can_decide (056): the AM / Manager above the employee, or a
--     Partner for any non-partner; never yourself. Unchanged here.
--   * Side effects keyed on status: task completion on approval (040), day
--     minimum on submission (045), e-mail (026), approval_events (056/057),
--     query rounds (057), 068's closed-job guard. Salary is attendance-based and
--     never reads timesheets; Earned Leave and the day minimum count only
--     pending / approved time. Job hours (app) and the budget limit (023) count
--     the same row whatever its status - a resubmission edits that row, so time
--     is never counted twice.
--
-- Changes (no table replaced, no row deleted):
--   1. Line-item status 'rejected' (with a mandatory reason in query_reason,
--      decided_by / decided_at). "Resubmitted" = pending with resubmitted_at
--      set; submitted_at records the latest submission. Both are stamped by the
--      database (trg_timesheet_stamp_submission), never by the client.
--   2. timesheet_entry_events - append-only audit, one row per line-item status
--      change or correction: action, from / to status, reason, actor, scope
--      (line | timesheet), batch, snapshot of the entry before and after.
--   3. timesheet_weeks - the parent timesheet (employee + week): counts per
--      status, overall status pending_review | partially_approved | queried |
--      partially_rejected | fully_approved | rejected, and the last
--      entire-timesheet decision (who, when, reason). Kept current by triggers.
--   4. RPCs (SECURITY DEFINER, all checks inside, row locks, one transaction):
--        timesheet_review_entry(entry, 'approve' | 'query' | 'reject', reason)
--        timesheet_review_week(employee, week, 'approve' | 'reject', reason, expected)
--      Entire approval approves every PENDING entry and is refused while any
--      entry is queried or rejected (the response names them). Entire rejection
--      rejects every pending / queried entry; approved entries keep their
--      approval. A decision on an entry that is no longer pending is refused,
--      so a repeated click changes nothing and sends nothing.
--   5. guard_timesheet_entry: the employee may correct and resubmit queried OR
--      rejected entries; approved entries stay locked. An approver decides
--      pending entries only (approve / query / reject, a reason for the last
--      two) - a queried / rejected entry is never approved directly. The
--      date-level "open query blocks the whole day" rule becomes line-level.
--   6. Date lock (055), query rounds (057), approval_events (057) and the
--      timesheet e-mails (026) understand 'rejected'.
--
-- Re-runnable. Apply with:
--   supabase db query --linked -f supabase/migrations/070_timesheet_line_item_review.sql
-- Tests: supabase/tests/070_timesheet_review/
-- ==============================================================================

BEGIN;

-- ---- 1. line-item status 'rejected', submission stamps -------------------------------
DO $$
DECLARE c RECORD;
BEGIN
  FOR c IN SELECT conname FROM pg_constraint
            WHERE conrelid = 'public.timesheet_entries'::regclass AND contype = 'c'
              AND pg_get_constraintdef(oid) ILIKE '%status%' AND pg_get_constraintdef(oid) ILIKE '%queried%'
  LOOP
    EXECUTE format('ALTER TABLE timesheet_entries DROP CONSTRAINT %I', c.conname);
  END LOOP;
END $$;
ALTER TABLE timesheet_entries ADD CONSTRAINT chk_timesheet_entry_status
  CHECK (status IN ('draft', 'pending', 'approved', 'queried', 'rejected'));
ALTER TABLE timesheet_entries ADD COLUMN IF NOT EXISTS submitted_at   TIMESTAMPTZ;
ALTER TABLE timesheet_entries ADD COLUMN IF NOT EXISTS resubmitted_at TIMESTAMPTZ;
CREATE INDEX IF NOT EXISTS idx_time_entries_profile_week ON timesheet_entries (organization_id, profile_id, week_start_date);

-- query rounds may now end in a rejection
ALTER TABLE timesheet_day_queries DROP CONSTRAINT IF EXISTS timesheet_day_queries_resolution_check;
ALTER TABLE timesheet_day_queries ADD CONSTRAINT timesheet_day_queries_resolution_check
  CHECK (resolution IN ('approved', 're_queried', 'resolved_by_approver', 'undone', 'rejected'));

-- Stamps submitted_at / resubmitted_at when the employee (re)submits; API
-- callers can never write them themselves.
CREATE OR REPLACE FUNCTION stamp_timesheet_submission()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
DECLARE v_owner BOOLEAN;
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF current_user IN ('authenticated', 'anon') THEN NEW.submitted_at := NULL; NEW.resubmitted_at := NULL; END IF;
    RETURN NEW;
  END IF;
  IF current_user IN ('authenticated', 'anon') THEN
    NEW.submitted_at := OLD.submitted_at; NEW.resubmitted_at := OLD.resubmitted_at;
  END IF;
  v_owner := COALESCE(auth_profile_id(), NEW.profile_id) = NEW.profile_id;
  IF v_owner AND NEW.status IN ('pending', 'approved') AND OLD.status IN ('draft', 'queried', 'rejected') THEN
    NEW.submitted_at := now();
    IF OLD.status IN ('queried', 'rejected') THEN NEW.resubmitted_at := now(); END IF;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION stamp_timesheet_submission() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_timesheet_stamp_submission ON timesheet_entries;
CREATE TRIGGER trg_timesheet_stamp_submission BEFORE INSERT OR UPDATE ON timesheet_entries
  FOR EACH ROW EXECUTE FUNCTION stamp_timesheet_submission();
-- (fires after trg_guard_timesheet_entry - triggers run in name order - so the
--  guard always sees the caller's own values)

-- ---- 2. line-item audit trail -------------------------------------------------------
CREATE TABLE IF NOT EXISTS timesheet_entry_events (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  entry_id        UUID NOT NULL,
  profile_id      UUID NOT NULL,
  work_date       DATE NOT NULL,
  week_start_date DATE NOT NULL,
  action          TEXT NOT NULL CHECK (action IN ('submitted', 'resubmitted', 'self_certified', 'approved',
                                                  'queried', 'rejected', 'reopened', 'corrected', 'resolved')),
  scope           TEXT NOT NULL DEFAULT 'line' CHECK (scope IN ('line', 'timesheet', 'day')),
  from_status     TEXT,
  to_status       TEXT NOT NULL,
  reason          TEXT,
  actor_id        UUID,
  actor_name      TEXT,
  batch_id        UUID,
  entry_before    JSONB,
  entry_after     JSONB NOT NULL,
  occurred_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_ts_entry_events_entry ON timesheet_entry_events (entry_id, occurred_at);
CREATE INDEX IF NOT EXISTS idx_ts_entry_events_week ON timesheet_entry_events (organization_id, profile_id, week_start_date);
ALTER TABLE timesheet_entry_events ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS timesheet_entry_events_select ON timesheet_entry_events;
CREATE POLICY timesheet_entry_events_select ON timesheet_entry_events FOR SELECT TO authenticated
  USING (organization_id = auth_org_id() AND (
    profile_id = auth_profile_id() OR approval_can_view(profile_id) OR actor_id = auth_profile_id()));
REVOKE ALL ON timesheet_entry_events FROM PUBLIC, anon, authenticated;
GRANT SELECT ON timesheet_entry_events TO authenticated;

CREATE OR REPLACE FUNCTION timesheet_entry_snapshot(t timesheet_entries)
RETURNS JSONB LANGUAGE sql IMMUTABLE AS $$
  SELECT jsonb_build_object('job_id', t.job_id, 'task_id', t.task_id, 'hours', t.hours, 'narration', t.narration,
                            'date', COALESCE(t.entry_date, t.week_start_date + t.day_index), 'status', t.status);
$$;

CREATE OR REPLACE FUNCTION log_timesheet_entry_event()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_actor  UUID := auth_profile_id();
  v_owner  BOOLEAN;
  v_action TEXT;
  v_scope  TEXT := COALESCE(NULLIF(current_setting('app.ts_review_scope', true), ''), 'line');
  v_batch  UUID := NULLIF(current_setting('app.ts_review_batch', true), '')::uuid;
  v_actor_eff UUID;
BEGIN
  v_owner := COALESCE(v_actor, NEW.profile_id) = NEW.profile_id;
  IF NEW.status IS DISTINCT FROM OLD.status THEN
    v_action := CASE
      WHEN NEW.status = 'pending' AND OLD.status = 'draft' AND v_owner THEN 'submitted'
      WHEN NEW.status = 'pending' AND OLD.status IN ('queried', 'rejected') AND v_owner THEN 'resubmitted'
      WHEN NEW.status = 'pending' THEN 'reopened'
      WHEN NEW.status = 'approved' AND v_owner THEN 'self_certified'
      WHEN NEW.status = 'approved' AND OLD.status IN ('queried', 'rejected') THEN 'resolved'
      WHEN NEW.status = 'approved' THEN 'approved'
      WHEN NEW.status = 'queried' THEN 'queried'
      WHEN NEW.status = 'rejected' THEN 'rejected'
      ELSE NULL END;
  ELSIF OLD.status IN ('queried', 'rejected')
        AND (NEW.hours, NEW.narration, NEW.job_id, NEW.task_id) IS DISTINCT FROM (OLD.hours, OLD.narration, OLD.job_id, OLD.task_id) THEN
    v_action := 'corrected';
  END IF;
  IF v_action IS NULL THEN RETURN NULL; END IF;
  v_actor_eff := COALESCE(v_actor, CASE WHEN v_action IN ('approved', 'queried', 'rejected', 'resolved') THEN NEW.decided_by END, NEW.profile_id);
  INSERT INTO timesheet_entry_events (organization_id, entry_id, profile_id, work_date, week_start_date, action, scope,
                                      from_status, to_status, reason, actor_id, actor_name, batch_id, entry_before, entry_after)
  VALUES (NEW.organization_id, NEW.id, NEW.profile_id, COALESCE(NEW.entry_date, NEW.week_start_date + NEW.day_index),
          NEW.week_start_date, v_action,
          CASE WHEN v_action IN ('submitted', 'resubmitted', 'corrected', 'self_certified') THEN 'line' ELSE v_scope END,
          OLD.status, NEW.status,
          CASE WHEN NEW.status IN ('queried', 'rejected') THEN NULLIF(btrim(NEW.query_reason), '') END,
          v_actor_eff, (SELECT full_name FROM profiles WHERE id = v_actor_eff), v_batch,
          timesheet_entry_snapshot(OLD), timesheet_entry_snapshot(NEW));
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION log_timesheet_entry_event() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_timesheet_entry_events ON timesheet_entries;
CREATE TRIGGER trg_timesheet_entry_events AFTER UPDATE ON timesheet_entries
  FOR EACH ROW EXECUTE FUNCTION log_timesheet_entry_event();

-- ---- 3. parent timesheet (employee + week) --------------------------------------------
CREATE TABLE IF NOT EXISTS timesheet_weeks (
  organization_id  UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  profile_id       UUID NOT NULL,
  week_start_date  DATE NOT NULL,
  status           TEXT NOT NULL CHECK (status IN ('draft', 'pending_review', 'partially_approved', 'queried',
                                                   'partially_rejected', 'fully_approved', 'rejected')),
  pending_count    INT NOT NULL DEFAULT 0,
  approved_count   INT NOT NULL DEFAULT 0,
  queried_count    INT NOT NULL DEFAULT 0,
  rejected_count   INT NOT NULL DEFAULT 0,
  draft_count      INT NOT NULL DEFAULT 0,
  submitted_hours  NUMERIC(8,2) NOT NULL DEFAULT 0,
  last_submitted_at TIMESTAMPTZ,
  decision         TEXT CHECK (decision IN ('approved_all', 'rejected_all')),
  decided_by       UUID,
  decided_at       TIMESTAMPTZ,
  decision_reason  TEXT,
  updated_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id, profile_id, week_start_date)
);
ALTER TABLE timesheet_weeks ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS timesheet_weeks_select ON timesheet_weeks;
CREATE POLICY timesheet_weeks_select ON timesheet_weeks FOR SELECT TO authenticated
  USING (organization_id = auth_org_id() AND (profile_id = auth_profile_id() OR approval_can_view(profile_id)));
REVOKE ALL ON timesheet_weeks FROM PUBLIC, anon, authenticated;
GRANT SELECT ON timesheet_weeks TO authenticated;

-- Overall status from the submitted line items (drafts are not part of it).
CREATE OR REPLACE FUNCTION timesheet_week_status(p_pending INT, p_approved INT, p_queried INT, p_rejected INT)
RETURNS TEXT LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE
    WHEN p_pending + p_approved + p_queried + p_rejected = 0 THEN 'draft'
    WHEN p_queried > 0 THEN 'queried'
    WHEN p_rejected = p_pending + p_approved + p_queried + p_rejected THEN 'rejected'
    WHEN p_approved = p_pending + p_approved + p_queried + p_rejected THEN 'fully_approved'
    WHEN p_rejected > 0 THEN 'partially_rejected'
    WHEN p_approved > 0 THEN 'partially_approved'
    ELSE 'pending_review' END;
$$;

CREATE OR REPLACE FUNCTION timesheet_week_refresh(p_org UUID, p_profile UUID, p_week DATE)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE c RECORD; v_status TEXT;
BEGIN
  SELECT count(*) FILTER (WHERE status = 'pending')  AS p,
         count(*) FILTER (WHERE status = 'approved') AS a,
         count(*) FILTER (WHERE status = 'queried')  AS q,
         count(*) FILTER (WHERE status = 'rejected') AS r,
         count(*) FILTER (WHERE status = 'draft')    AS d,
         COALESCE(sum(hours) FILTER (WHERE status <> 'draft'), 0) AS h,
         max(submitted_at) AS s,
         count(*) AS n
    INTO c FROM timesheet_entries
   WHERE organization_id = p_org AND profile_id = p_profile AND week_start_date = p_week;
  IF c.n = 0 THEN
    DELETE FROM timesheet_weeks WHERE organization_id = p_org AND profile_id = p_profile AND week_start_date = p_week
      AND decision IS NULL;
    UPDATE timesheet_weeks SET status = 'draft', pending_count = 0, approved_count = 0, queried_count = 0,
           rejected_count = 0, draft_count = 0, submitted_hours = 0, updated_at = now()
     WHERE organization_id = p_org AND profile_id = p_profile AND week_start_date = p_week;
    RETURN 'draft';
  END IF;
  v_status := timesheet_week_status(c.p::int, c.a::int, c.q::int, c.r::int);
  INSERT INTO timesheet_weeks (organization_id, profile_id, week_start_date, status, pending_count, approved_count,
                               queried_count, rejected_count, draft_count, submitted_hours, last_submitted_at, updated_at)
  VALUES (p_org, p_profile, p_week, v_status, c.p, c.a, c.q, c.r, c.d, c.h, c.s, now())
  ON CONFLICT (organization_id, profile_id, week_start_date) DO UPDATE
    SET status = EXCLUDED.status, pending_count = EXCLUDED.pending_count, approved_count = EXCLUDED.approved_count,
        queried_count = EXCLUDED.queried_count, rejected_count = EXCLUDED.rejected_count,
        draft_count = EXCLUDED.draft_count, submitted_hours = EXCLUDED.submitted_hours,
        last_submitted_at = EXCLUDED.last_submitted_at, updated_at = now()
    WHERE (timesheet_weeks.status, timesheet_weeks.pending_count, timesheet_weeks.approved_count,
           timesheet_weeks.queried_count, timesheet_weeks.rejected_count, timesheet_weeks.draft_count,
           timesheet_weeks.submitted_hours, timesheet_weeks.last_submitted_at)
      IS DISTINCT FROM (EXCLUDED.status, EXCLUDED.pending_count, EXCLUDED.approved_count, EXCLUDED.queried_count,
           EXCLUDED.rejected_count, EXCLUDED.draft_count, EXCLUDED.submitted_hours, EXCLUDED.last_submitted_at);
  RETURN v_status;
END;
$$;
REVOKE ALL ON FUNCTION timesheet_week_refresh(uuid, uuid, date) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION sync_timesheet_weeks()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE w RECORD;
BEGIN
  IF TG_OP = 'INSERT' THEN
    FOR w IN SELECT DISTINCT organization_id, profile_id, week_start_date FROM new_rows LOOP
      PERFORM timesheet_week_refresh(w.organization_id, w.profile_id, w.week_start_date);
    END LOOP;
  ELSIF TG_OP = 'DELETE' THEN
    FOR w IN SELECT DISTINCT organization_id, profile_id, week_start_date FROM old_rows LOOP
      PERFORM timesheet_week_refresh(w.organization_id, w.profile_id, w.week_start_date);
    END LOOP;
  ELSE
    FOR w IN SELECT DISTINCT organization_id, profile_id, week_start_date FROM new_rows
             UNION SELECT DISTINCT organization_id, profile_id, week_start_date FROM old_rows LOOP
      PERFORM timesheet_week_refresh(w.organization_id, w.profile_id, w.week_start_date);
    END LOOP;
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION sync_timesheet_weeks() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_timesheet_weeks_ins ON timesheet_entries;
DROP TRIGGER IF EXISTS trg_timesheet_weeks_upd ON timesheet_entries;
DROP TRIGGER IF EXISTS trg_timesheet_weeks_del ON timesheet_entries;
CREATE TRIGGER trg_timesheet_weeks_ins AFTER INSERT ON timesheet_entries
  REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION sync_timesheet_weeks();
CREATE TRIGGER trg_timesheet_weeks_upd AFTER UPDATE ON timesheet_entries
  REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION sync_timesheet_weeks();
CREATE TRIGGER trg_timesheet_weeks_del AFTER DELETE ON timesheet_entries
  REFERENCING OLD TABLE AS old_rows FOR EACH STATEMENT EXECUTE FUNCTION sync_timesheet_weeks();

-- backfill every existing week
DO $$
DECLARE w RECORD;
BEGIN
  FOR w IN SELECT DISTINCT organization_id, profile_id, week_start_date FROM timesheet_entries LOOP
    PERFORM timesheet_week_refresh(w.organization_id, w.profile_id, w.week_start_date);
  END LOOP;
END $$;

-- ---- 4. guard, date lock, history, rounds, e-mail: 'rejected' + line-level ----------
CREATE OR REPLACE FUNCTION guard_timesheet_entry()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
DECLARE
  v_me UUID := auth_profile_id();
  v_content BOOLEAN;
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') THEN RETURN NEW; END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'draft' OR NEW.decided_by IS NOT NULL OR NEW.decided_at IS NOT NULL
       OR NEW.approved_by IS NOT NULL OR NEW.approved_at IS NOT NULL THEN
      RAISE EXCEPTION 'New time entries start as drafts.' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.profile_id IS DISTINCT FROM OLD.profile_id OR NEW.organization_id IS DISTINCT FROM OLD.organization_id
     OR NEW.approved_by IS DISTINCT FROM OLD.approved_by OR NEW.approved_at IS DISTINCT FROM OLD.approved_at THEN
    RAISE EXCEPTION 'That change to a time entry is not allowed.' USING ERRCODE = '42501';
  END IF;
  -- Hours, job, date, narration … - everything except the decision columns.
  v_content := (to_jsonb(NEW) - 'status' - 'query_reason' - 'decided_by' - 'decided_at' - 'updated_at'
                 - 'submitted_at' - 'resubmitted_at')
               IS DISTINCT FROM
               (to_jsonb(OLD) - 'status' - 'query_reason' - 'decided_by' - 'decided_at' - 'updated_at'
                 - 'submitted_at' - 'resubmitted_at');

  IF OLD.profile_id = v_me THEN
    IF NEW.decided_by IS DISTINCT FROM OLD.decided_by OR NEW.decided_at IS DISTINCT FROM OLD.decided_at THEN
      RAISE EXCEPTION 'You cannot record a decision on your own timesheet.' USING ERRCODE = '42501';
    END IF;
    IF OLD.status NOT IN ('draft', 'queried', 'rejected') THEN
      RAISE EXCEPTION 'Submitted or approved time entries can no longer be changed.' USING ERRCODE = '42501';
    END IF;
    IF NEW.status = OLD.status THEN
      IF NEW.query_reason IS DISTINCT FROM OLD.query_reason THEN
        RAISE EXCEPTION 'Only your approver can query an entry.' USING ERRCODE = '42501';
      END IF;
      RETURN NEW;                                   -- editing a draft / queried / rejected entry
    END IF;
    IF NEW.status = 'pending' OR (NEW.status = 'approved' AND auth_is_partner()) THEN
      IF NEW.status = 'pending' AND OLD.status IN ('queried', 'rejected') THEN
        RETURN NEW;                                 -- resubmitting a queried / rejected entry (the reason stays on record)
      END IF;
      IF COALESCE(NEW.query_reason, '') <> '' THEN
        RAISE EXCEPTION 'Only your approver can query an entry.' USING ERRCODE = '42501';
      END IF;
      RETURN NEW;                                   -- submit / partner self-certifies
    END IF;
    RAISE EXCEPTION 'Only your approver can approve your timesheet.' USING ERRCODE = '42501';
  END IF;

  IF NOT timesheet_can_decide(OLD.profile_id) THEN
    RAISE EXCEPTION 'You cannot change someone else''s time entries.' USING ERRCODE = '42501';
  END IF;
  IF v_content THEN
    RAISE EXCEPTION 'An approver cannot change the hours, job or narration of an entry.' USING ERRCODE = '42501';
  END IF;
  IF NEW.status = 'approved' AND NEW.decided_by = v_me AND OLD.status = 'pending' THEN
    RETURN NEW;
  END IF;
  IF NEW.status = 'approved' AND OLD.status IN ('queried', 'rejected') THEN
    RAISE EXCEPTION 'A % entry cannot be approved directly. Wait for the employee to resubmit it, or resolve the query first.',
      OLD.status USING ERRCODE = '42501';
  END IF;
  IF OLD.status = 'pending' AND NEW.status IN ('queried', 'rejected') AND NEW.decided_by = v_me
     AND btrim(COALESCE(NEW.query_reason, '')) <> '' THEN RETURN NEW; END IF;
  IF OLD.status IN ('pending', 'approved', 'queried', 'rejected') AND NEW.status = 'pending' AND NEW.decided_by IS NULL THEN
    RETURN NEW;                                     -- undo a decision
  END IF;
  RAISE EXCEPTION 'That timesheet status change is not allowed.' USING ERRCODE = '42501';
END;
$$;
REVOKE ALL ON FUNCTION guard_timesheet_entry() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION guard_timesheet_date_locked()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
DECLARE
  v_date DATE := COALESCE(NEW.entry_date, NEW.week_start_date + NEW.day_index);
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') THEN RETURN NEW; END IF;
  IF NEW.status <> 'draft' THEN RETURN NEW; END IF;
  IF TG_OP = 'UPDATE'
     AND v_date IS NOT DISTINCT FROM COALESCE(OLD.entry_date, OLD.week_start_date + OLD.day_index)
     AND NEW.profile_id IS NOT DISTINCT FROM OLD.profile_id THEN
    RETURN NEW;                                   -- a draft edited on its own date
  END IF;

  IF EXISTS (
       SELECT 1 FROM timesheet_entries t
       WHERE t.organization_id = NEW.organization_id AND t.profile_id = NEW.profile_id AND t.id <> NEW.id
         AND COALESCE(t.entry_date, t.week_start_date + t.day_index) = v_date
         AND t.status IN ('pending', 'approved'))
     AND NOT EXISTS (
       SELECT 1 FROM timesheet_entries t
       WHERE t.organization_id = NEW.organization_id AND t.profile_id = NEW.profile_id AND t.id <> NEW.id
         AND COALESCE(t.entry_date, t.week_start_date + t.day_index) = v_date
         AND t.status IN ('queried', 'rejected')) THEN
    RAISE EXCEPTION 'Time for % is already submitted and locked - choose a date that is not submitted yet.',
      to_char(v_date, 'Dy DD Mon YYYY') USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION guard_timesheet_date_locked() FROM PUBLIC, anon, authenticated;

-- (approval_events_action_check is left as 064 set it: 'rejected' is already an
--  allowed action, so the timesheet history needs no change to it.)
CREATE OR REPLACE FUNCTION approval_events_timesheets()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  r RECORD;
  v_actor UUID := auth_profile_id();
  v_action TEXT;
BEGIN
  FOR r IN
    SELECT n.organization_id, n.profile_id,
           COALESCE(n.entry_date, n.week_start_date + n.day_index) AS work_date,
           min(n.week_start_date) AS week_start, n.status AS to_status,
           string_agg(DISTINCT o.status, ',') AS from_status,
           max(n.decided_by::text)::uuid AS decided_by,
           max(n.query_reason) AS query_reason,
           sum(n.hours) AS hours, count(*) AS entries,
           jsonb_agg(DISTINCT n.job_id) AS jobs
      FROM new_rows n JOIN old_rows o ON o.id = n.id
     WHERE n.status IS DISTINCT FROM o.status
     GROUP BY n.organization_id, n.profile_id, COALESCE(n.entry_date, n.week_start_date + n.day_index), n.status
  LOOP
    v_action := CASE r.to_status
      WHEN 'approved' THEN CASE WHEN COALESCE(v_actor, r.decided_by) = r.profile_id THEN 'self_certified' ELSE 'approved' END
      WHEN 'queried'  THEN 'rejected'
      WHEN 'rejected' THEN 'rejected'
      WHEN 'pending'  THEN CASE WHEN COALESCE(v_actor, r.profile_id) = r.profile_id THEN 'submitted' ELSE 'reopened' END
      ELSE NULL END;
    CONTINUE WHEN v_action IS NULL;
    PERFORM approval_log(r.organization_id, 'timesheet', r.profile_id || ':' || r.work_date, r.profile_id, v_action,
      r.from_status, r.to_status, COALESCE(v_actor, r.decided_by, r.profile_id),
      CASE WHEN r.to_status IN ('queried', 'rejected') THEN r.query_reason END,
      jsonb_build_object('date', r.work_date, 'week_start', r.week_start, 'jobs', r.jobs,
                         'hours', r.hours, 'entries', r.entries));
  END LOOP;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION timesheet_day_query_rounds()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  r RECORD;
  v_actor UUID := auth_profile_id();
  v_by UUID;
BEGIN
  FOR r IN
    SELECT n.organization_id, n.profile_id,
           COALESCE(n.entry_date, n.week_start_date + n.day_index) AS work_date,
           min(n.week_start_date) AS week_start, n.status AS to_status,
           bool_or(o.status = 'queried') AS from_queried,
           max(n.decided_by::text)::uuid AS decided_by,
           max(NULLIF(btrim(n.query_reason), '')) AS reason
      FROM new_rows n JOIN old_rows o ON o.id = n.id
     WHERE n.status IS DISTINCT FROM o.status
     GROUP BY n.organization_id, n.profile_id, COALESCE(n.entry_date, n.week_start_date + n.day_index), n.status
  LOOP
    v_by := COALESCE(v_actor, r.decided_by);

    IF r.to_status = 'queried' THEN
      -- a resubmitted round that is queried again closes; a new round opens
      UPDATE timesheet_day_queries SET status = 'closed', resolution = 're_queried', resolved_by = v_by, resolved_at = now()
       WHERE organization_id = r.organization_id AND profile_id = r.profile_id AND work_date = r.work_date
         AND status = 'resubmitted';
      IF NOT timesheet_day_query_open(r.organization_id, r.profile_id, r.work_date) THEN
        INSERT INTO timesheet_day_queries (organization_id, profile_id, work_date, week_start_date, round, status,
                                           raised_by, reason, original_entries)
        SELECT r.organization_id, r.profile_id, r.work_date, r.week_start,
               COALESCE((SELECT max(round) FROM timesheet_day_queries
                          WHERE organization_id = r.organization_id AND profile_id = r.profile_id
                            AND work_date = r.work_date), 0) + 1,
               'open', v_by, COALESCE(r.reason, ''),
               timesheet_day_snapshot(r.organization_id, r.profile_id, r.work_date);
      END IF;

    ELSIF r.to_status = 'pending' AND r.from_queried AND COALESCE(v_actor, r.profile_id) = r.profile_id THEN
      -- the employee resubmits the queried date (070: once no entry of it is still queried)
      CONTINUE WHEN EXISTS (SELECT 1 FROM timesheet_entries t
                             WHERE t.organization_id = r.organization_id AND t.profile_id = r.profile_id
                               AND COALESCE(t.entry_date, t.week_start_date + t.day_index) = r.work_date
                               AND t.status = 'queried');
      UPDATE timesheet_day_queries
         SET status = 'resubmitted', resubmitted_at = now(),
             resubmitted_entries = timesheet_day_snapshot(r.organization_id, r.profile_id, r.work_date)
       WHERE organization_id = r.organization_id AND profile_id = r.profile_id AND work_date = r.work_date
         AND status IN ('open', 'responded');

    ELSIF r.to_status = 'pending' AND COALESCE(v_actor, r.profile_id) <> r.profile_id THEN
      -- an approver undid a decision: any round still running on the date ends
      UPDATE timesheet_day_queries SET status = 'closed', resolution = 'undone', resolved_by = v_by, resolved_at = now()
       WHERE organization_id = r.organization_id AND profile_id = r.profile_id AND work_date = r.work_date
         AND status <> 'closed';

    ELSIF r.to_status = 'approved' THEN
      CONTINUE WHEN EXISTS (SELECT 1 FROM timesheet_entries t
                             WHERE t.organization_id = r.organization_id AND t.profile_id = r.profile_id
                               AND COALESCE(t.entry_date, t.week_start_date + t.day_index) = r.work_date
                               AND t.status IN ('pending', 'queried'));
      UPDATE timesheet_day_queries SET status = 'closed', resolution = 'approved', resolved_by = v_by, resolved_at = now()
       WHERE organization_id = r.organization_id AND profile_id = r.profile_id AND work_date = r.work_date
         AND status = 'resubmitted';

    ELSIF r.to_status = 'rejected' THEN
      -- 070: a rejection ends the conversation on the date once nothing of it is still queried
      CONTINUE WHEN EXISTS (SELECT 1 FROM timesheet_entries t
                             WHERE t.organization_id = r.organization_id AND t.profile_id = r.profile_id
                               AND COALESCE(t.entry_date, t.week_start_date + t.day_index) = r.work_date
                               AND t.status = 'queried');
      UPDATE timesheet_day_queries SET status = 'closed', resolution = 'rejected', resolved_by = v_by, resolved_at = now()
       WHERE organization_id = r.organization_id AND profile_id = r.profile_id AND work_date = r.work_date
         AND status <> 'closed';
    END IF;
  END LOOP;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION timesheet_day_query_rounds() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION notif_timesheets_changed()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  r RECORD;
  v_actor UUID := auth_profile_id();
BEGIN
  -- submitted
  FOR r IN
    SELECT n.organization_id, n.profile_id, n.week_start_date,
           sum(n.hours) AS hours, count(*) AS entry_count,
           min(n.entry_date) AS first_date, max(n.entry_date) AS last_date,
           jsonb_agg(jsonb_build_object(
             'date', n.entry_date, 'job_code', j.job_code, 'task', t.title,
             'hours', n.hours, 'narration', left(n.narration, 300)
           ) ORDER BY n.entry_date, j.job_code) AS entries
    FROM new_rows n
    JOIN old_rows o ON o.id = n.id
    JOIN jobs j ON j.organization_id = n.organization_id AND j.id = n.job_id
    LEFT JOIN tasks t ON t.organization_id = n.organization_id AND t.id = n.task_id
    WHERE o.status IN ('draft', 'queried', 'rejected') AND n.status = 'pending'
      AND v_actor IS NOT NULL AND n.profile_id = v_actor
    GROUP BY n.organization_id, n.profile_id, n.week_start_date
  LOOP
    BEGIN
      PERFORM notif_enqueue(
        r.organization_id, r.profile_id, 'timesheet_submitted', 'profiles', r.profile_id,
        format('timesheet_submitted:%s:%s:%s', r.profile_id, r.week_start_date, txid_current()),
        notif_approvers(r.organization_id, r.profile_id, 0),
        '{}'::uuid[],
        jsonb_build_object(
          'employee_id', r.profile_id,
          'employee_name', notif_name(r.profile_id),
          'week_start', r.week_start_date,
          'first_date', r.first_date,
          'last_date', r.last_date,
          'hours', r.hours,
          'entry_count', r.entry_count,
          'entries', r.entries
        ),
        v_actor
      );
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'email notification (timesheet_submitted) not queued for %: %', r.profile_id, SQLERRM;
    END;
  END LOOP;

  -- approved / queried (rejected) by someone other than the owner
  FOR r IN
    SELECT n.organization_id, n.profile_id, n.week_start_date, n.status,
           sum(n.hours) AS hours, count(*) AS entry_count,
           (array_agg(n.decided_by) FILTER (WHERE n.decided_by IS NOT NULL))[1] AS decided_by,
           max(n.decided_at) AS decided_at,
           min(NULLIF(trim(n.query_reason), '')) AS query_reason,
           jsonb_agg(jsonb_build_object(
             'date', n.entry_date, 'job_code', j.job_code, 'task', t.title,
             'hours', n.hours, 'narration', left(n.narration, 300)
           ) ORDER BY n.entry_date, j.job_code) AS entries
    FROM new_rows n
    JOIN old_rows o ON o.id = n.id
    JOIN jobs j ON j.organization_id = n.organization_id AND j.id = n.job_id
    LEFT JOIN tasks t ON t.organization_id = n.organization_id AND t.id = n.task_id
    WHERE o.status = 'pending' AND n.status IN ('approved', 'queried', 'rejected')
      AND n.profile_id IS DISTINCT FROM v_actor
    GROUP BY n.organization_id, n.profile_id, n.week_start_date, n.status
  LOOP
    BEGIN
      PERFORM notif_enqueue(
        r.organization_id, r.profile_id,
        CASE WHEN r.status = 'approved' THEN 'timesheet_approved' ELSE 'timesheet_rejected' END,
        'profiles', r.profile_id,
        format('timesheet_%s:%s:%s:%s', r.status, r.profile_id, r.week_start_date, txid_current()),
        ARRAY[r.profile_id],
        '{}'::uuid[],
        jsonb_build_object(
          'employee_id', r.profile_id,
          'employee_name', notif_name(r.profile_id),
          'week_start', r.week_start_date,
          'hours', r.hours,
          'entry_count', r.entry_count,
          'entries', r.entries,
          'decided_by_name', notif_name(COALESCE(r.decided_by, v_actor)),
          'decided_at', COALESCE(r.decided_at, now()),
          'rejection_reason', r.query_reason,
          'decision', r.status
        ),
        COALESCE(v_actor, r.decided_by)
      );
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'email notification (timesheet decision) not queued for %: %', r.profile_id, SQLERRM;
    END;
  END LOOP;
  RETURN NULL;
END;
$$;

-- ---- 5. review RPCs --------------------------------------------------------------------
-- One line item: approve / query / reject a PENDING entry.
CREATE OR REPLACE FUNCTION timesheet_review_entry(p_entry UUID, p_action TEXT, p_reason TEXT DEFAULT NULL)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_me     UUID := auth_profile_id();
  v_org    UUID := auth_org_id();
  v_reason TEXT := btrim(COALESCE(p_reason, ''));
  e        timesheet_entries%ROWTYPE;
  v_new    TEXT;
BEGIN
  IF v_me IS NULL THEN RAISE EXCEPTION 'Not signed in.' USING ERRCODE = '42501'; END IF;
  IF p_action IS NULL OR p_action NOT IN ('approve', 'query', 'reject') THEN
    RAISE EXCEPTION 'Unknown review action.' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO e FROM timesheet_entries WHERE organization_id = v_org AND id = p_entry FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Time entry not found.' USING ERRCODE = 'P0002'; END IF;
  IF NOT approval_can_decide(e.profile_id) THEN
    RAISE EXCEPTION 'You cannot decide this timesheet.' USING ERRCODE = '42501';
  END IF;
  IF e.status <> 'pending' THEN
    RAISE EXCEPTION 'This entry is already % - refresh to see the latest status.',
      CASE e.status WHEN 'queried' THEN 'queried' WHEN 'rejected' THEN 'rejected' WHEN 'approved' THEN 'approved'
                    ELSE 'not submitted' END USING ERRCODE = '40001';
  END IF;
  IF p_action <> 'approve' AND length(v_reason) < 5 THEN
    RAISE EXCEPTION '% needs a comment of at least 5 characters.',
      CASE p_action WHEN 'query' THEN 'A query' ELSE 'A rejection' END USING ERRCODE = '22023';
  END IF;
  v_new := CASE p_action WHEN 'approve' THEN 'approved' WHEN 'query' THEN 'queried' ELSE 'rejected' END;
  PERFORM set_config('app.ts_review_scope', 'line', true);
  PERFORM set_config('app.ts_review_batch', gen_random_uuid()::text, true);
  UPDATE timesheet_entries
     SET status = v_new,
         query_reason = CASE WHEN p_action = 'approve' THEN query_reason ELSE v_reason END,
         decided_by = v_me, decided_at = now()
   WHERE id = p_entry;
  RETURN v_new;
END;
$$;
REVOKE ALL ON FUNCTION timesheet_review_entry(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION timesheet_review_entry(uuid, text, text) TO authenticated;

-- The whole timesheet (employee + week).
--   approve: every PENDING entry; refused while any entry is queried or rejected
--            (the error lists them). Entries already approved keep their approval.
--   reject : every PENDING or QUERIED entry, with the mandatory reason; approved
--            entries keep their approval.
-- p_expected: the number of entries the reviewer confirmed - refused if the
-- timesheet changed meanwhile.
CREATE OR REPLACE FUNCTION timesheet_review_week(p_profile UUID, p_week DATE, p_action TEXT,
                                                 p_reason TEXT DEFAULT NULL, p_expected INT DEFAULT NULL)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_me     UUID := auth_profile_id();
  v_org    UUID := auth_org_id();
  v_reason TEXT := btrim(COALESCE(p_reason, ''));
  v_batch  UUID := gen_random_uuid();
  v_list   TEXT;
  v_n      INT;
  v_status TEXT;
BEGIN
  IF v_me IS NULL THEN RAISE EXCEPTION 'Not signed in.' USING ERRCODE = '42501'; END IF;
  IF p_action IS NULL OR p_action NOT IN ('approve', 'reject') THEN
    RAISE EXCEPTION 'Unknown review action.' USING ERRCODE = '22023';
  END IF;
  IF NOT approval_can_decide(p_profile) THEN
    RAISE EXCEPTION 'You cannot decide this timesheet.' USING ERRCODE = '42501';
  END IF;
  -- lock the whole timesheet: a second reviewer waits, then sees the result
  PERFORM 1 FROM timesheet_entries
   WHERE organization_id = v_org AND profile_id = p_profile AND week_start_date = p_week AND status <> 'draft'
   ORDER BY id FOR UPDATE;
  PERFORM set_config('app.ts_review_scope', 'timesheet', true);
  PERFORM set_config('app.ts_review_batch', v_batch::text, true);

  IF p_action = 'approve' THEN
    SELECT string_agg(to_char(COALESCE(t.entry_date, t.week_start_date + t.day_index), 'Dy DD Mon') || ' ' ||
                      j.job_code || ' ' || trim(to_char(t.hours, 'FM990.##')) || 'h (' || t.status || ')', '; '
                      ORDER BY COALESCE(t.entry_date, t.week_start_date + t.day_index), j.job_code)
      INTO v_list
      FROM timesheet_entries t JOIN jobs j ON j.organization_id = t.organization_id AND j.id = t.job_id
     WHERE t.organization_id = v_org AND t.profile_id = p_profile AND t.week_start_date = p_week
       AND t.status IN ('queried', 'rejected');
    IF v_list IS NOT NULL THEN
      RAISE EXCEPTION 'Resolve these entries first, or decide the others one by one: %', v_list USING ERRCODE = '22023';
    END IF;
    SELECT count(*) INTO v_n FROM timesheet_entries
     WHERE organization_id = v_org AND profile_id = p_profile AND week_start_date = p_week AND status = 'pending';
    IF v_n = 0 THEN
      RAISE EXCEPTION 'Nothing in this timesheet is waiting for approval.' USING ERRCODE = '40001';
    END IF;
    IF p_expected IS NOT NULL AND p_expected <> v_n THEN
      RAISE EXCEPTION 'The timesheet changed since you opened it (% entries waiting, not %). Refresh and try again.',
        v_n, p_expected USING ERRCODE = '40001';
    END IF;
    UPDATE timesheet_entries SET status = 'approved', decided_by = v_me, decided_at = now()
     WHERE organization_id = v_org AND profile_id = p_profile AND week_start_date = p_week AND status = 'pending';
  ELSE
    IF length(v_reason) < 5 THEN
      RAISE EXCEPTION 'A rejection reason of at least 5 characters is required.' USING ERRCODE = '22023';
    END IF;
    SELECT count(*) INTO v_n FROM timesheet_entries
     WHERE organization_id = v_org AND profile_id = p_profile AND week_start_date = p_week
       AND status IN ('pending', 'queried');
    IF v_n = 0 THEN
      RAISE EXCEPTION 'Nothing in this timesheet is left to reject.' USING ERRCODE = '40001';
    END IF;
    IF p_expected IS NOT NULL AND p_expected <> v_n THEN
      RAISE EXCEPTION 'The timesheet changed since you opened it (% entries to reject, not %). Refresh and try again.',
        v_n, p_expected USING ERRCODE = '40001';
    END IF;
    UPDATE timesheet_entries SET status = 'rejected', query_reason = v_reason, decided_by = v_me, decided_at = now()
     WHERE organization_id = v_org AND profile_id = p_profile AND week_start_date = p_week
       AND status IN ('pending', 'queried');
  END IF;

  v_status := timesheet_week_refresh(v_org, p_profile, p_week);
  UPDATE timesheet_weeks
     SET decision = CASE WHEN p_action = 'approve' THEN 'approved_all' ELSE 'rejected_all' END,
         decided_by = v_me, decided_at = now(),
         decision_reason = CASE WHEN p_action = 'reject' THEN v_reason END, updated_at = now()
   WHERE organization_id = v_org AND profile_id = p_profile AND week_start_date = p_week;
  RETURN jsonb_build_object('action', p_action, 'entries', v_n, 'status', v_status, 'batch_id', v_batch);
END;
$$;
REVOKE ALL ON FUNCTION timesheet_review_week(uuid, date, text, text, int) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION timesheet_review_week(uuid, date, text, text, int) TO authenticated;

-- ---- 6. live updates ----------------------------------------------------------------------
DO $$
DECLARE t TEXT;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN RETURN; END IF;
  FOREACH t IN ARRAY ARRAY['timesheet_weeks'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_publication_tables
                    WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = t) THEN
      EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I', t);
    END IF;
  END LOOP;
END $$;

COMMIT;
