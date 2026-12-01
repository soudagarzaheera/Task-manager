-- ==============================================================================
-- 068: JOB CODE CLOSURE APPROVAL WITH RESTRICTED BILLING STATUS
-- ==============================================================================
-- Inspected first:
--   * jobs (001): status open / in_progress / under_review / closed, plus
--     closing_note and closed_at. Until now the app closed a job directly
--     (UPDATE jobs SET status = 'closed') and jobs_update (032) allowed that to
--     any Assistant Manager and above. Closing still requires no open tasks and
--     no timesheet day waiting for approval (app check, repeated here).
--   * Closed-job rules already in the database: no new tasks
--     (trg_tasks_closed_job, 025); timesheet task completion ignores closed jobs
--     (040). Nothing stopped NEW time being booked against a closed job through
--     the API - added below (section 6). Expense lines are attached to a
--     client, not a job (065), so no expense rule depends on job status.
--   * notif_job_closed() (026/042) e-mails the team when a job moves into
--     'closed' - still fires, now when the Partner approves.
--   * audit_logs (001/036) is the audit trail; email_notifications via
--     notif_enqueue() (027) is the notification system.
--
-- Workflow (three separate concepts):
--   jobs.status                         active (open / in_progress / ...) | closed
--   job_closure_requests.billing_status pending | billed | na
--   job_closure_requests.status         awaiting_billing | awaiting_partner |
--                                       approved | rejected
--
--   1. An Assistant Manager or Manager calls request_job_closure(). The job
--      stays active; a request is created (awaiting_billing, billing pending).
--   2. The ONE designated billing AM (job_closure_settings, chosen by a
--      Partner) calls set_job_closure_billing_status(). Pending keeps it
--      awaiting_billing; Billed / N/A moves it to awaiting_partner.
--   3. A Partner calls decide_job_closure(). Approve is refused while billing is
--      Pending (checked again here, under a row lock, so two Partners can never
--      both decide). Approve closes the job; reject leaves it active and needs
--      a reason. The requester can then raise a new request.
--
-- Security:
--   * job_closure_requests (which holds billing_status) is readable ONLY by
--     Partners and the currently designated billing AM (RLS). Other AMs,
--     Managers and employees get no rows - through the app, the REST API,
--     Realtime or any query. Nobody has INSERT / UPDATE / DELETE on it; every
--     change goes through the SECURITY DEFINER functions below, which check
--     the caller themselves.
--   * The requester sees only what is mirrored on the job row: that a closure
--     was requested (by whom, when), and the Partner's approval or rejection
--     with its reason. Never the billing status, and never the
--     awaiting_billing / awaiting_partner stage (which would reveal it).
--   * trg_jobs_closure_guard: an API caller can no longer close a job directly
--     or write the closure_* columns. Reopening a closed job is unchanged.
--   * The designated AM is resolved on every call (auth_is_billing_am()), so a
--     change of designated AM takes effect immediately; the AM must be an
--     active, not deleted Assistant Manager.
--
-- Re-runnable. Apply with:
--   supabase db query --linked -f supabase/migrations/068_job_closure_approval.sql
-- Tests: supabase/tests/068_job_closure/ (PGlite, see its README).
-- ==============================================================================

BEGIN;

-- ---- 1. designated billing AM (one per organization) --------------------------
CREATE TABLE IF NOT EXISTS job_closure_settings (
  organization_id       UUID PRIMARY KEY REFERENCES organizations(id) ON DELETE CASCADE,
  billing_am_profile_id UUID,
  updated_by            UUID,
  updated_at            TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT fk_jcs_billing_am FOREIGN KEY (organization_id, billing_am_profile_id)
    REFERENCES profiles(organization_id, id) ON DELETE SET NULL (billing_am_profile_id),
  CONSTRAINT fk_jcs_updated_by FOREIGN KEY (organization_id, updated_by)
    REFERENCES profiles(organization_id, id) ON DELETE SET NULL (updated_by)
);
ALTER TABLE job_closure_settings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON job_closure_settings FROM PUBLIC, anon, authenticated;
GRANT SELECT ON job_closure_settings TO authenticated;
-- Who the designated AM is, is not confidential (Partners show it; the AM
-- needs to know). Writes: set_job_closure_billing_am() only.
DROP POLICY IF EXISTS job_closure_settings_select ON job_closure_settings;
CREATE POLICY job_closure_settings_select ON job_closure_settings FOR SELECT TO authenticated
  USING (organization_id = auth_org_id());

-- Is the signed-in user the organization's designated billing AM, right now?
CREATE OR REPLACE FUNCTION auth_is_billing_am()
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1
      FROM job_closure_settings s
      JOIN profiles p ON p.organization_id = s.organization_id AND p.id = s.billing_am_profile_id
     WHERE p.auth_user_id = auth.uid()
       AND p.is_active
       AND p.deleted_at IS NULL
       AND p.role = 'assistant_manager'
  );
$$;
REVOKE ALL ON FUNCTION auth_is_billing_am() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION auth_is_billing_am() TO authenticated;

-- ---- 2. closure requests (holds billing_status) --------------------------------
CREATE TABLE IF NOT EXISTS job_closure_requests (
  id                         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id            UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  job_id                     UUID NOT NULL,
  status                     TEXT NOT NULL DEFAULT 'awaiting_billing'
    CHECK (status IN ('awaiting_billing', 'awaiting_partner', 'approved', 'rejected')),
  billing_status             TEXT NOT NULL DEFAULT 'pending'
    CHECK (billing_status IN ('pending', 'billed', 'na')),
  closing_note               TEXT NOT NULL,
  -- snapshot for the billing AM / Partners, who may not see every job,
  -- client or profile through the other tables' company rules
  job_code                   TEXT NOT NULL,
  job_title                  TEXT NOT NULL,
  client_id                  UUID,
  client_name                TEXT,
  requested_by               UUID,
  requested_by_name          TEXT NOT NULL,
  requested_at               TIMESTAMPTZ NOT NULL DEFAULT now(),
  billing_status_updated_by  UUID,
  billing_status_updated_by_name TEXT,
  billing_status_updated_at  TIMESTAMPTZ,
  decided_by                 UUID,
  decided_by_name            TEXT,
  decided_at                 TIMESTAMPTZ,
  rejection_reason           TEXT,
  created_at                 TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at                 TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT uq_job_closure_requests_org_id UNIQUE (organization_id, id),
  CONSTRAINT fk_jcr_job FOREIGN KEY (organization_id, job_id)
    REFERENCES jobs(organization_id, id) ON DELETE CASCADE,
  CONSTRAINT fk_jcr_requested_by FOREIGN KEY (organization_id, requested_by)
    REFERENCES profiles(organization_id, id) ON DELETE SET NULL (requested_by),
  CONSTRAINT fk_jcr_billing_by FOREIGN KEY (organization_id, billing_status_updated_by)
    REFERENCES profiles(organization_id, id) ON DELETE SET NULL (billing_status_updated_by),
  CONSTRAINT fk_jcr_decided_by FOREIGN KEY (organization_id, decided_by)
    REFERENCES profiles(organization_id, id) ON DELETE SET NULL (decided_by),
  -- stage always follows billing while the request is open
  CONSTRAINT ck_jcr_stage CHECK (
    (status = 'awaiting_billing' AND billing_status = 'pending') OR
    (status = 'awaiting_partner' AND billing_status IN ('billed', 'na')) OR
    (status = 'approved' AND billing_status IN ('billed', 'na') AND decided_at IS NOT NULL) OR
    (status = 'rejected' AND decided_at IS NOT NULL AND rejection_reason IS NOT NULL)
  )
);
-- one open request per job code
CREATE UNIQUE INDEX IF NOT EXISTS uq_job_closure_requests_open
  ON job_closure_requests (organization_id, job_id)
  WHERE status IN ('awaiting_billing', 'awaiting_partner');
CREATE INDEX IF NOT EXISTS idx_job_closure_requests_org_status
  ON job_closure_requests (organization_id, status, requested_at DESC);

ALTER TABLE job_closure_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON job_closure_requests FROM PUBLIC, anon, authenticated;
GRANT SELECT ON job_closure_requests TO authenticated;
DROP POLICY IF EXISTS job_closure_requests_select ON job_closure_requests;
CREATE POLICY job_closure_requests_select ON job_closure_requests FOR SELECT TO authenticated
  USING (organization_id = auth_org_id() AND (auth_rank() >= 90 OR auth_is_billing_am()));
-- No INSERT / UPDATE / DELETE policy or privilege: functions below only.

-- ---- 3. what the requester may see, on the job row -----------------------------
ALTER TABLE jobs ADD COLUMN IF NOT EXISTS closure_request_id       UUID;
ALTER TABLE jobs ADD COLUMN IF NOT EXISTS closure_requested_by     UUID;
ALTER TABLE jobs ADD COLUMN IF NOT EXISTS closure_requested_at     TIMESTAMPTZ;
ALTER TABLE jobs ADD COLUMN IF NOT EXISTS closure_approved_by      UUID;
ALTER TABLE jobs ADD COLUMN IF NOT EXISTS closure_approved_at      TIMESTAMPTZ;
ALTER TABLE jobs ADD COLUMN IF NOT EXISTS closure_rejected_by      UUID;
ALTER TABLE jobs ADD COLUMN IF NOT EXISTS closure_rejected_at      TIMESTAMPTZ;
ALTER TABLE jobs ADD COLUMN IF NOT EXISTS closure_rejection_reason TEXT;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'fk_jobs_closure_requested_by') THEN
    ALTER TABLE jobs ADD CONSTRAINT fk_jobs_closure_requested_by FOREIGN KEY (organization_id, closure_requested_by)
      REFERENCES profiles(organization_id, id) ON DELETE SET NULL (closure_requested_by);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'fk_jobs_closure_approved_by') THEN
    ALTER TABLE jobs ADD CONSTRAINT fk_jobs_closure_approved_by FOREIGN KEY (organization_id, closure_approved_by)
      REFERENCES profiles(organization_id, id) ON DELETE SET NULL (closure_approved_by);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'fk_jobs_closure_rejected_by') THEN
    ALTER TABLE jobs ADD CONSTRAINT fk_jobs_closure_rejected_by FOREIGN KEY (organization_id, closure_rejected_by)
      REFERENCES profiles(organization_id, id) ON DELETE SET NULL (closure_rejected_by);
  END IF;
END;
$$;

-- ---- 4. no direct closing through the API --------------------------------------
-- SECURITY DEFINER functions (decide_job_closure, generate_scheduled_jobs, ...)
-- run as the function owner and are not affected.
CREATE OR REPLACE FUNCTION guard_job_closure()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') THEN RETURN NEW; END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.status = 'closed'
       OR NEW.closure_request_id IS NOT NULL OR NEW.closure_requested_by IS NOT NULL OR NEW.closure_requested_at IS NOT NULL
       OR NEW.closure_approved_by IS NOT NULL OR NEW.closure_approved_at IS NOT NULL
       OR NEW.closure_rejected_by IS NOT NULL OR NEW.closure_rejected_at IS NOT NULL OR NEW.closure_rejection_reason IS NOT NULL THEN
      RAISE EXCEPTION 'A job code cannot be raised as closed.' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;
  IF NEW.status = 'closed' AND OLD.status IS DISTINCT FROM 'closed' THEN
    RAISE EXCEPTION 'Job % can only be closed by a Partner approving its closure request.', OLD.job_code
      USING ERRCODE = '42501';
  END IF;
  IF NEW.closure_request_id       IS DISTINCT FROM OLD.closure_request_id
  OR NEW.closure_requested_by     IS DISTINCT FROM OLD.closure_requested_by
  OR NEW.closure_requested_at     IS DISTINCT FROM OLD.closure_requested_at
  OR NEW.closure_approved_by      IS DISTINCT FROM OLD.closure_approved_by
  OR NEW.closure_approved_at      IS DISTINCT FROM OLD.closure_approved_at
  OR NEW.closure_rejected_by      IS DISTINCT FROM OLD.closure_rejected_by
  OR NEW.closure_rejected_at      IS DISTINCT FROM OLD.closure_rejected_at
  OR NEW.closure_rejection_reason IS DISTINCT FROM OLD.closure_rejection_reason THEN
    RAISE EXCEPTION 'Closure details change only through the closure request workflow.' USING ERRCODE = '42501';
  END IF;
  -- closed_at / closing_note belong to the approval (a reopen may keep them)
  IF OLD.status = 'closed' AND NEW.status = 'closed'
     AND (NEW.closed_at IS DISTINCT FROM OLD.closed_at OR NEW.closing_note IS DISTINCT FROM OLD.closing_note) THEN
    RAISE EXCEPTION 'The closing details of a closed job cannot be changed.' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION guard_job_closure() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_jobs_closure_guard ON jobs;
CREATE TRIGGER trg_jobs_closure_guard BEFORE INSERT OR UPDATE ON jobs
  FOR EACH ROW EXECUTE FUNCTION guard_job_closure();

-- ---- 5. workflow functions -----------------------------------------------------
CREATE OR REPLACE FUNCTION job_closure_audit(
  p_org UUID, p_actor UUID, p_action TEXT, p_request UUID, p_old JSONB, p_new JSONB)
RETURNS VOID LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  INSERT INTO audit_logs (organization_id, actor_profile_id, action, entity_type, entity_id, old_values, new_values)
  VALUES (p_org, p_actor, p_action, 'job_closure_requests', p_request::text, p_old, p_new);
$$;
REVOKE ALL ON FUNCTION job_closure_audit(uuid, uuid, text, uuid, jsonb, jsonb) FROM PUBLIC, anon, authenticated;

-- What still stands in the way of closing a job (same checks as the app's
-- closeJob(): open tasks, timesheet days waiting for approval). NULL = none.
CREATE OR REPLACE FUNCTION job_closure_blocker(p_org UUID, p_job UUID)
RETURNS TEXT LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE n INT;
BEGIN
  SELECT count(*) INTO n FROM tasks
   WHERE organization_id = p_org AND job_id = p_job AND status <> 'completed';
  IF n > 0 THEN
    RETURN format('%s task%s still open on this job. Finish or drop %s first.',
                  n, CASE WHEN n = 1 THEN ' is' ELSE 's are' END, CASE WHEN n = 1 THEN 'it' ELSE 'them' END);
  END IF;
  SELECT count(*) INTO n FROM timesheet_entries
   WHERE organization_id = p_org AND job_id = p_job AND status = 'pending';
  IF n > 0 THEN
    RETURN format('%s timesheet entr%s on this job %s still waiting for approval. Approve or query %s first.',
                  n, CASE WHEN n = 1 THEN 'y' ELSE 'ies' END, CASE WHEN n = 1 THEN 'is' ELSE 'are' END,
                  CASE WHEN n = 1 THEN 'it' ELSE 'them' END);
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION job_closure_blocker(uuid, uuid) FROM PUBLIC, anon, authenticated;

-- 5a. Request closure: Assistant Manager or Manager.
CREATE OR REPLACE FUNCTION request_job_closure(p_job UUID, p_note TEXT)
RETURNS UUID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_me    UUID := auth_profile_id();
  v_org   UUID := auth_org_id();
  v_rank  INT  := auth_rank();
  v_job   jobs%ROWTYPE;
  v_note  TEXT := btrim(COALESCE(p_note, ''));
  v_block TEXT;
  v_id    UUID;
  v_client TEXT;
  v_am    UUID;
BEGIN
  IF v_me IS NULL THEN RAISE EXCEPTION 'Not signed in.' USING ERRCODE = '42501'; END IF;
  IF v_rank NOT IN (60, 70) THEN
    RAISE EXCEPTION 'Only an Assistant Manager or Manager can request a job code closure.' USING ERRCODE = '42501';
  END IF;
  IF NOT auth_job_visible(p_job) THEN
    RAISE EXCEPTION 'Job code not found.' USING ERRCODE = 'P0002';
  END IF;
  SELECT * INTO v_job FROM jobs WHERE organization_id = v_org AND id = p_job FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Job code not found.' USING ERRCODE = 'P0002'; END IF;
  IF v_job.status = 'closed' THEN
    RAISE EXCEPTION 'Job % is already closed.', v_job.job_code USING ERRCODE = '22023';
  END IF;
  IF v_job.is_overhead THEN
    RAISE EXCEPTION 'Overhead codes are not closed.' USING ERRCODE = '22023';
  END IF;
  IF v_job.closure_request_id IS NOT NULL THEN
    RAISE EXCEPTION 'A closure request for % is already waiting for a decision.', v_job.job_code USING ERRCODE = '23505';
  END IF;
  IF length(v_note) < 5 THEN
    RAISE EXCEPTION 'A closing note is required (at least 5 characters).' USING ERRCODE = '22023';
  END IF;
  v_block := job_closure_blocker(v_org, p_job);
  IF v_block IS NOT NULL THEN
    RAISE EXCEPTION 'Cannot request closure of % yet: %', v_job.job_code, v_block USING ERRCODE = '22023';
  END IF;

  SELECT name INTO v_client FROM clients WHERE organization_id = v_org AND id = v_job.client_id;

  INSERT INTO job_closure_requests (organization_id, job_id, closing_note, job_code, job_title,
                                    client_id, client_name, requested_by, requested_by_name)
  VALUES (v_org, p_job, v_note, v_job.job_code, v_job.title, v_job.client_id, v_client,
          v_me, COALESCE((SELECT full_name FROM profiles WHERE id = v_me), 'Unknown'))
  RETURNING id INTO v_id;

  UPDATE jobs SET closure_request_id = v_id, closure_requested_by = v_me, closure_requested_at = now(),
                  closure_rejected_by = NULL, closure_rejected_at = NULL, closure_rejection_reason = NULL,
                  updated_at = now()
   WHERE organization_id = v_org AND id = p_job;

  PERFORM job_closure_audit(v_org, v_me, 'job_closure_requested', v_id, NULL,
    jsonb_build_object('job_id', p_job, 'job_code', v_job.job_code, 'status', 'awaiting_billing',
                       'billing_status', 'pending', 'closing_note', v_note));

  -- Notify the designated billing AM (billing details are theirs to see).
  BEGIN
    SELECT s.billing_am_profile_id INTO v_am FROM job_closure_settings s WHERE s.organization_id = v_org;
    IF v_am IS NOT NULL THEN
      PERFORM notif_enqueue(v_org, v_am, 'job_closure_billing_needed', 'job_closure_requests', v_id,
        format('job_closure_billing_needed:%s:%s', v_id, v_am), ARRAY[v_am], '{}'::uuid[],
        jsonb_build_object('job_id', p_job, 'job_code', v_job.job_code, 'job_title', v_job.title,
          'client_name', v_client, 'requested_by_name', notif_name(v_me), 'requested_at', now(),
          'closing_note', v_note),
        v_me);
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'email notification (job_closure_billing_needed) not queued for %: %', v_id, SQLERRM;
  END;
  RETURN v_id;
END;
$$;
REVOKE ALL ON FUNCTION request_job_closure(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION request_job_closure(uuid, text) TO authenticated;

-- 5b. Billing status: the designated billing AM only.
CREATE OR REPLACE FUNCTION set_job_closure_billing_status(p_request UUID, p_status TEXT)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_me  UUID := auth_profile_id();
  v_org UUID := auth_org_id();
  v_req job_closure_requests%ROWTYPE;
  v_new TEXT;
  v_partners UUID[];
BEGIN
  IF v_me IS NULL OR NOT auth_is_billing_am() THEN
    RAISE EXCEPTION 'Only the designated billing Assistant Manager can change billing status.' USING ERRCODE = '42501';
  END IF;
  IF p_status IS NULL OR p_status NOT IN ('pending', 'billed', 'na') THEN
    RAISE EXCEPTION 'Billing status must be Pending, Billed or N/A.' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_req FROM job_closure_requests WHERE organization_id = v_org AND id = p_request FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Closure request not found.' USING ERRCODE = 'P0002'; END IF;
  IF v_req.status NOT IN ('awaiting_billing', 'awaiting_partner') THEN
    RAISE EXCEPTION 'This closure request is already %; its billing status can no longer be changed.', v_req.status
      USING ERRCODE = '22023';
  END IF;
  IF v_req.billing_status = p_status THEN RETURN v_req.status; END IF;
  v_new := CASE WHEN p_status = 'pending' THEN 'awaiting_billing' ELSE 'awaiting_partner' END;

  UPDATE job_closure_requests
     SET billing_status = p_status, status = v_new,
         billing_status_updated_by = v_me,
         billing_status_updated_by_name = COALESCE((SELECT full_name FROM profiles WHERE id = v_me), 'Unknown'),
         billing_status_updated_at = now(), updated_at = now()
   WHERE id = p_request;

  PERFORM job_closure_audit(v_org, v_me, 'job_closure_billing_status_changed', p_request,
    jsonb_build_object('billing_status', v_req.billing_status, 'status', v_req.status),
    jsonb_build_object('billing_status', p_status, 'status', v_new));

  -- Pending -> Billed / N/A: the request is now ready for a Partner.
  IF v_req.billing_status = 'pending' THEN
    BEGIN
      SELECT array_agg(p.id) INTO v_partners FROM profiles p
       WHERE p.organization_id = v_org AND p.role = 'partner' AND p.is_active AND p.deleted_at IS NULL;
      IF cardinality(v_partners) > 0 THEN
        PERFORM notif_enqueue(v_org, v_req.requested_by, 'job_closure_ready_for_approval', 'job_closure_requests', p_request,
          format('job_closure_ready:%s:%s', p_request, extract(epoch FROM now())::bigint), v_partners, '{}'::uuid[],
          jsonb_build_object('job_id', v_req.job_id, 'job_code', v_req.job_code, 'job_title', v_req.job_title,
            'client_name', v_req.client_name, 'requested_by_name', v_req.requested_by_name,
            'requested_at', v_req.requested_at, 'billing_status', p_status,
            'billing_updated_by_name', notif_name(v_me), 'closing_note', v_req.closing_note),
          v_me);
      END IF;
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'email notification (job_closure_ready_for_approval) not queued for %: %', p_request, SQLERRM;
    END;
  END IF;
  RETURN v_new;
END;
$$;
REVOKE ALL ON FUNCTION set_job_closure_billing_status(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION set_job_closure_billing_status(uuid, text) TO authenticated;

-- 5c. Approve / reject: Partners only. Atomic - the request row is locked, and
-- only an open request can be decided, so a second Partner is refused.
CREATE OR REPLACE FUNCTION decide_job_closure(p_request UUID, p_approve BOOLEAN, p_reason TEXT DEFAULT NULL)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_me     UUID := auth_profile_id();
  v_org    UUID := auth_org_id();
  v_req    job_closure_requests%ROWTYPE;
  v_job    jobs%ROWTYPE;
  v_name   TEXT;
  v_reason TEXT := btrim(COALESCE(p_reason, ''));
  v_block  TEXT;
  v_now    TIMESTAMPTZ := now();
BEGIN
  IF v_me IS NULL OR auth_rank() < 90 THEN
    RAISE EXCEPTION 'Only a Partner can approve or reject a job code closure.' USING ERRCODE = '42501';
  END IF;
  IF p_approve IS NULL THEN RAISE EXCEPTION 'Approve or reject?' USING ERRCODE = '22023'; END IF;
  SELECT * INTO v_req FROM job_closure_requests WHERE organization_id = v_org AND id = p_request FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Closure request not found.' USING ERRCODE = 'P0002'; END IF;
  IF v_req.status IN ('approved', 'rejected') THEN
    RAISE EXCEPTION 'This closure request was already % by %.', v_req.status, COALESCE(v_req.decided_by_name, 'another Partner')
      USING ERRCODE = '40001';
  END IF;
  v_name := COALESCE((SELECT full_name FROM profiles WHERE id = v_me), 'Unknown');
  SELECT * INTO v_job FROM jobs WHERE organization_id = v_org AND id = v_req.job_id FOR UPDATE;

  IF p_approve THEN
    IF v_req.billing_status = 'pending' OR v_req.status <> 'awaiting_partner' THEN
      RAISE EXCEPTION 'Billing status is still Pending - the designated billing AM must mark it Billed or N/A before closure can be approved.'
        USING ERRCODE = '22023';
    END IF;
    v_block := job_closure_blocker(v_org, v_req.job_id);
    IF v_block IS NOT NULL THEN
      RAISE EXCEPTION 'Cannot close % yet: %', v_req.job_code, v_block USING ERRCODE = '22023';
    END IF;
    UPDATE job_closure_requests
       SET status = 'approved', decided_by = v_me, decided_by_name = v_name, decided_at = v_now, updated_at = v_now
     WHERE id = p_request;
    UPDATE jobs
       SET status = 'closed',
           closed_at = CASE WHEN status = 'closed' THEN closed_at ELSE v_now END,
           closing_note = CASE WHEN status = 'closed' THEN closing_note ELSE v_req.closing_note END,
           closure_request_id = NULL, closure_approved_by = v_me, closure_approved_at = v_now, updated_at = v_now
     WHERE organization_id = v_org AND id = v_req.job_id;
    PERFORM job_closure_audit(v_org, v_me, 'job_closure_approved', p_request,
      jsonb_build_object('status', v_req.status, 'job_status', v_job.status),
      jsonb_build_object('status', 'approved', 'job_status', 'closed', 'billing_status', v_req.billing_status,
                         'decided_by', v_me, 'decided_by_name', v_name, 'decided_at', v_now));
  ELSE
    IF length(v_reason) < 5 THEN
      RAISE EXCEPTION 'A rejection reason is required (at least 5 characters).' USING ERRCODE = '22023';
    END IF;
    UPDATE job_closure_requests
       SET status = 'rejected', decided_by = v_me, decided_by_name = v_name, decided_at = v_now,
           rejection_reason = v_reason, updated_at = v_now
     WHERE id = p_request;
    UPDATE jobs
       SET closure_request_id = NULL, closure_rejected_by = v_me, closure_rejected_at = v_now,
           closure_rejection_reason = v_reason, updated_at = v_now
     WHERE organization_id = v_org AND id = v_req.job_id AND closure_request_id = p_request;
    PERFORM job_closure_audit(v_org, v_me, 'job_closure_rejected', p_request,
      jsonb_build_object('status', v_req.status),
      jsonb_build_object('status', 'rejected', 'job_status', v_job.status, 'decided_by', v_me,
                         'decided_by_name', v_name, 'decided_at', v_now, 'rejection_reason', v_reason));
  END IF;

  -- Tell the requester. No billing status in this e-mail.
  BEGIN
    IF v_req.requested_by IS NOT NULL THEN
      PERFORM notif_enqueue(v_org, v_req.requested_by,
        CASE WHEN p_approve THEN 'job_closure_approved' ELSE 'job_closure_rejected' END,
        'job_closure_requests', p_request,
        format('job_closure_decided:%s', p_request), ARRAY[v_req.requested_by], '{}'::uuid[],
        jsonb_build_object('job_id', v_req.job_id, 'job_code', v_req.job_code, 'job_title', v_req.job_title,
          'client_name', v_req.client_name, 'requested_at', v_req.requested_at,
          'decided_by_name', v_name, 'decided_at', v_now,
          'rejection_reason', CASE WHEN p_approve THEN NULL ELSE v_reason END),
        v_me);
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'email notification (job_closure decision) not queued for %: %', p_request, SQLERRM;
  END;
  RETURN CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END;
END;
$$;
REVOKE ALL ON FUNCTION decide_job_closure(uuid, boolean, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION decide_job_closure(uuid, boolean, text) TO authenticated;

-- 5d. Choose / change the designated billing AM: Partners only.
CREATE OR REPLACE FUNCTION set_job_closure_billing_am(p_profile UUID)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_me  UUID := auth_profile_id();
  v_org UUID := auth_org_id();
  v_old UUID;
BEGIN
  IF v_me IS NULL OR auth_rank() < 90 THEN
    RAISE EXCEPTION 'Only a Partner can choose the designated billing Assistant Manager.' USING ERRCODE = '42501';
  END IF;
  IF p_profile IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM profiles WHERE organization_id = v_org AND id = p_profile
          AND role = 'assistant_manager' AND is_active AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'The designated billing AM must be an active Assistant Manager of this organization.'
      USING ERRCODE = '22023';
  END IF;
  SELECT billing_am_profile_id INTO v_old FROM job_closure_settings WHERE organization_id = v_org FOR UPDATE;
  INSERT INTO job_closure_settings (organization_id, billing_am_profile_id, updated_by, updated_at)
  VALUES (v_org, p_profile, v_me, now())
  ON CONFLICT (organization_id) DO UPDATE
    SET billing_am_profile_id = EXCLUDED.billing_am_profile_id, updated_by = EXCLUDED.updated_by, updated_at = now();
  INSERT INTO audit_logs (organization_id, actor_profile_id, action, entity_type, entity_id, old_values, new_values)
  VALUES (v_org, v_me, 'job_closure_billing_am_changed', 'job_closure_settings', v_org::text,
          jsonb_build_object('billing_am_profile_id', v_old), jsonb_build_object('billing_am_profile_id', p_profile));
END;
$$;
REVOKE ALL ON FUNCTION set_job_closure_billing_am(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION set_job_closure_billing_am(uuid) TO authenticated;

-- ---- 6. no new or submitted time on a closed job -------------------------------
-- Existing approved / pending / queried rows stay as they are (history), and an
-- approver can still decide a pending row. Blocked for API callers: a new
-- entry on a closed job, moving an entry onto one, changing its hours or date,
-- and (re)submitting one. Moving an entry OFF a closed job is allowed.
CREATE OR REPLACE FUNCTION guard_timesheet_closed_job()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
DECLARE v_code TEXT;
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') THEN RETURN NEW; END IF;
  SELECT job_code INTO v_code FROM jobs
   WHERE organization_id = NEW.organization_id AND id = NEW.job_id AND status = 'closed';
  IF NOT FOUND THEN RETURN NEW; END IF;
  IF TG_OP = 'INSERT'
     OR NEW.job_id IS DISTINCT FROM OLD.job_id
     OR NEW.hours IS DISTINCT FROM OLD.hours
     OR NEW.entry_date IS DISTINCT FROM OLD.entry_date
     OR (NEW.status = 'pending' AND OLD.status IS DISTINCT FROM 'pending') THEN
    RAISE EXCEPTION 'Job % is closed - no more time can be booked or submitted against it.', v_code
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION guard_timesheet_closed_job() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_timesheet_closed_job ON timesheet_entries;
CREATE TRIGGER trg_timesheet_closed_job BEFORE INSERT OR UPDATE ON timesheet_entries
  FOR EACH ROW EXECUTE FUNCTION guard_timesheet_closed_job();

-- ---- 7. live updates (Realtime applies the SELECT policies above) --------------
DO $$
DECLARE t TEXT;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN RETURN; END IF;
  FOREACH t IN ARRAY ARRAY['job_closure_requests', 'job_closure_settings'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_publication_tables
                    WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = t) THEN
      EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I', t);
    END IF;
  END LOOP;
END;
$$;

COMMIT;
