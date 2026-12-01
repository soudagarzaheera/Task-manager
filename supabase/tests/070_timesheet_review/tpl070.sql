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
-- @@GUARD@@
REVOKE ALL ON FUNCTION guard_timesheet_entry() FROM PUBLIC, anon, authenticated;

-- @@DATELOCK@@
REVOKE ALL ON FUNCTION guard_timesheet_date_locked() FROM PUBLIC, anon, authenticated;

-- (approval_events_action_check is left as 064 set it: 'rejected' is already an
--  allowed action, so the timesheet history needs no change to it.)
-- @@EVENTS057@@

-- @@ROUNDS@@
REVOKE ALL ON FUNCTION timesheet_day_query_rounds() FROM PUBLIC, anon, authenticated;

-- @@NOTIF@@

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
