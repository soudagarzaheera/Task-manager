-- ==============================================================================
-- 074: EXPENSE CLAIMS - REVIEW ONE EXPENSE AT A TIME
-- ==============================================================================
-- Inspected first:
--   * expense_claims (001/062/064) is the submission: draft -> submitted ->
--     approved / rejected -> included_in_payroll (064). guard_expense_claim()
--     (064) governs header status changes; approval_can_decide() (056) says who
--     decides (the AM / Manager above the employee, or a Partner for any
--     non-partner; never yourself). approval_events_claims() (064) logs header
--     changes.
--   * expense_claim_lines (001/062/064/065) are the expenses. They had no status
--     of their own: approving the claim approved every line, and
--     finalize_payroll() (064) reimbursed the sum of ALL lines of an approved
--     claim.
--
-- Changes (no table replaced, no row deleted):
--   1. Each line gets its own review status: pending | queried | approved |
--      rejected, with review_remark (the query or rejection remark, mandatory
--      for both), reviewed_by / reviewed_at, and the employee's reply to a query
--      (response, responded_at).
--      Existing lines take their claim's outcome: lines of approved / included /
--      paid claims are 'approved', lines of rejected claims 'rejected', all
--      others 'pending'. So history and existing payroll totals are unchanged.
--   2. expense_claims.review_state - the overall picture of the lines, kept
--      current by trigger: pending_review | partially_reviewed | queried |
--      fully_approved | partially_approved | rejected.
--      The claim header status keeps the 064 workflow: it stays 'submitted'
--      while any line is pending or queried, and is settled automatically once
--      every line is decided - 'approved' when at least one line is approved
--      (only approved lines are reimbursed), 'rejected' when all are rejected.
--   3. expense_line_events - append-only audit of every line decision / reply.
--   4. RPCs (SECURITY DEFINER, checks inside, row locks, one transaction):
--        expense_review_line(line, 'approve' | 'query' | 'reject', remark)
--            decides ONE line; never touches the other lines.
--        expense_respond_line(line, reply)
--            the employee answers a query (after correcting the line if
--            needed); the line goes back to pending for the reviewer.
--        expense_review_claim(claim, 'approve' | 'reject', remark)
--            the existing whole-submission action: approve = every PENDING
--            line (refused while a line is queried); reject = every pending or
--            queried line. Lines already decided keep their decision.
--   5. Owner may correct a QUERIED line of a submitted claim (amount, date,
--      category, description, client, receipt); everything else about lines
--      is as before (draft claims only). Review columns are never written
--      directly by API callers.
--   6. finalize_payroll() reimburses approved lines only.
--   7. Older app builds that approve / reject the claim header directly still
--      work: the decision is applied to the pending (and, for a rejection,
--      queried) lines; a direct approval is refused while a line is queried.
--
-- Depends on 056, 062, 064, 065. Re-runnable. Apply with:
--   supabase db query --linked -f supabase/migrations/074_expense_line_review.sql
-- Tests: supabase/tests/072_074_access_and_expenses/
-- ==============================================================================

BEGIN;

-- ---- 1. line review columns ------------------------------------------------------------
ALTER TABLE expense_claim_lines
  ADD COLUMN IF NOT EXISTS review_status TEXT NOT NULL DEFAULT 'pending',
  ADD COLUMN IF NOT EXISTS review_remark TEXT,
  ADD COLUMN IF NOT EXISTS reviewed_by   UUID REFERENCES profiles(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS reviewed_at   TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS response      TEXT,
  ADD COLUMN IF NOT EXISTS responded_at  TIMESTAMPTZ;
ALTER TABLE expense_claim_lines DROP CONSTRAINT IF EXISTS chk_claim_lines_review_status;
ALTER TABLE expense_claim_lines ADD CONSTRAINT chk_claim_lines_review_status
  CHECK (review_status IN ('pending', 'queried', 'approved', 'rejected'));
ALTER TABLE expense_claim_lines DROP CONSTRAINT IF EXISTS chk_claim_lines_review_text;
ALTER TABLE expense_claim_lines ADD CONSTRAINT chk_claim_lines_review_text CHECK (
  (review_remark IS NULL OR length(review_remark) <= 1000) AND (response IS NULL OR length(response) <= 1000));
CREATE INDEX IF NOT EXISTS idx_claim_lines_claim_status ON expense_claim_lines (claim_id, review_status);

ALTER TABLE expense_claims ADD COLUMN IF NOT EXISTS review_state TEXT;
ALTER TABLE expense_claims DROP CONSTRAINT IF EXISTS chk_expense_claims_review_state;
ALTER TABLE expense_claims ADD CONSTRAINT chk_expense_claims_review_state CHECK (review_state IS NULL OR review_state IN
  ('pending_review', 'partially_reviewed', 'queried', 'fully_approved', 'partially_approved', 'rejected'));

-- ---- 2. audit trail -----------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS expense_line_events (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  line_id         UUID NOT NULL,
  claim_id        UUID NOT NULL,
  profile_id      UUID NOT NULL,
  action          TEXT NOT NULL CHECK (action IN ('approved', 'queried', 'rejected', 'responded', 'corrected', 'reopened')),
  scope           TEXT NOT NULL DEFAULT 'line' CHECK (scope IN ('line', 'claim')),
  from_status     TEXT,
  to_status       TEXT NOT NULL,
  remark          TEXT,
  actor_id        UUID,
  actor_name      TEXT,
  line_before     JSONB,
  line_after      JSONB NOT NULL,
  occurred_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_expense_line_events_claim ON expense_line_events (claim_id, occurred_at);
ALTER TABLE expense_line_events ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS expense_line_events_select ON expense_line_events;
CREATE POLICY expense_line_events_select ON expense_line_events FOR SELECT TO authenticated
  USING (organization_id = auth_org_id() AND (
    profile_id = auth_profile_id() OR approval_can_view(profile_id) OR actor_id = auth_profile_id()));
REVOKE ALL ON expense_line_events FROM PUBLIC, anon, authenticated;
GRANT SELECT ON expense_line_events TO authenticated;

-- ---- 3. existing lines take their claim's outcome ------------------------------------------
UPDATE expense_claim_lines l
   SET review_status = CASE WHEN c.status = 'rejected' THEN 'rejected' ELSE 'approved' END,
       reviewed_by = c.approved_by, reviewed_at = c.approved_at
  FROM expense_claims c
 WHERE c.id = l.claim_id AND l.review_status = 'pending' AND l.reviewed_at IS NULL
   AND c.status IN ('approved', 'rejected', 'included_in_payroll', 'paid');

-- ---- 4. overall state of a claim -------------------------------------------------------------
CREATE OR REPLACE FUNCTION expense_claim_review_state(p_claim UUID)
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT CASE
    WHEN n = 0 THEN NULL
    WHEN q > 0 THEN 'queried'
    WHEN p = n THEN 'pending_review'
    WHEN p > 0 THEN 'partially_reviewed'
    WHEN a = n THEN 'fully_approved'
    WHEN r = n THEN 'rejected'
    ELSE 'partially_approved' END
  FROM (SELECT count(*) n,
               count(*) FILTER (WHERE review_status = 'pending')  p,
               count(*) FILTER (WHERE review_status = 'queried')  q,
               count(*) FILTER (WHERE review_status = 'approved') a,
               count(*) FILTER (WHERE review_status = 'rejected') r
          FROM expense_claim_lines WHERE claim_id = p_claim) s;
$$;
REVOKE ALL ON FUNCTION expense_claim_review_state(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION expense_claim_review_state(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION refresh_expense_claim_review_state()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_claim UUID;
BEGIN
  FOREACH v_claim IN ARRAY ARRAY[CASE WHEN TG_OP <> 'INSERT' THEN OLD.claim_id END,
                                 CASE WHEN TG_OP <> 'DELETE' THEN NEW.claim_id END] LOOP
    CONTINUE WHEN v_claim IS NULL;
    UPDATE expense_claims SET review_state = expense_claim_review_state(v_claim)
     WHERE id = v_claim AND review_state IS DISTINCT FROM expense_claim_review_state(v_claim);
  END LOOP;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION refresh_expense_claim_review_state() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_claim_lines_review_state ON expense_claim_lines;
CREATE TRIGGER trg_claim_lines_review_state AFTER INSERT OR UPDATE OR DELETE ON expense_claim_lines
  FOR EACH ROW EXECUTE FUNCTION refresh_expense_claim_review_state();

UPDATE expense_claims c SET review_state = expense_claim_review_state(c.id)
 WHERE review_state IS DISTINCT FROM expense_claim_review_state(c.id);

-- ---- 5. line guard: review columns only through the RPCs; corrections of queried lines -------
-- Runs as the caller (not SECURITY DEFINER), so current_user tells API callers
-- apart from the RPCs / triggers, exactly like guard_expense_claim (064).
CREATE OR REPLACE FUNCTION guard_expense_claim_line()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
DECLARE v_status TEXT;
BEGIN
  -- the RPCs and triggers below run as the function owner
  IF current_user NOT IN ('authenticated', 'anon') THEN RETURN NEW; END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.review_status <> 'pending' OR NEW.review_remark IS NOT NULL OR NEW.reviewed_by IS NOT NULL
       OR NEW.reviewed_at IS NOT NULL OR NEW.response IS NOT NULL OR NEW.responded_at IS NOT NULL THEN
      RAISE EXCEPTION 'A new expense starts as pending.' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;
  IF (NEW.review_status, NEW.review_remark, NEW.reviewed_by, NEW.reviewed_at, NEW.response, NEW.responded_at)
     IS DISTINCT FROM (OLD.review_status, OLD.review_remark, OLD.reviewed_by, OLD.reviewed_at, OLD.response, OLD.responded_at) THEN
    RAISE EXCEPTION 'Expense review status is changed through the review actions only.' USING ERRCODE = '42501';
  END IF;
  IF NEW.claim_id IS DISTINCT FROM OLD.claim_id THEN
    RAISE EXCEPTION 'An expense cannot be moved to another claim.' USING ERRCODE = '42501';
  END IF;
  SELECT status INTO v_status FROM expense_claims WHERE id = OLD.claim_id;
  IF v_status = 'draft' THEN RETURN NEW; END IF;
  IF v_status = 'submitted' AND OLD.review_status = 'queried' THEN RETURN NEW; END IF;   -- correcting a queried expense
  RAISE EXCEPTION 'Only a queried expense can be corrected after the claim is submitted.' USING ERRCODE = '42501';
END;
$$;
REVOKE ALL ON FUNCTION guard_expense_claim_line() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_guard_expense_claim_line ON expense_claim_lines;
CREATE TRIGGER trg_guard_expense_claim_line BEFORE INSERT OR UPDATE ON expense_claim_lines
  FOR EACH ROW EXECUTE FUNCTION guard_expense_claim_line();

-- Owner: draft claims (062) or a queried line of a submitted claim (074).
DROP POLICY IF EXISTS expense_claim_lines_update ON expense_claim_lines;
CREATE POLICY expense_claim_lines_update ON expense_claim_lines FOR UPDATE TO authenticated
  USING (claim_id IN (SELECT id FROM expense_claims
                       WHERE organization_id = auth_org_id() AND profile_id = auth_profile_id()
                         AND (status = 'draft' OR (status = 'submitted' AND expense_claim_lines.review_status = 'queried'))))
  WITH CHECK (claim_id IN (SELECT id FROM expense_claims
                            WHERE organization_id = auth_org_id() AND profile_id = auth_profile_id()
                              AND status IN ('draft', 'submitted')));

-- ---- 6. audit trigger -------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION expense_line_snapshot(l expense_claim_lines)
RETURNS JSONB LANGUAGE sql IMMUTABLE AS $$
  SELECT jsonb_build_object('date', l.expense_date, 'category', l.category, 'description', l.description,
                            'amount', l.amount, 'client_id', l.client_id, 'job_id', l.job_id,
                            'receipt', l.receipt_name, 'status', l.review_status);
$$;

CREATE OR REPLACE FUNCTION log_expense_line_event()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_owner  UUID;
  v_org    UUID;
  v_actor  UUID := auth_profile_id();
  v_action TEXT;
  v_remark TEXT;
BEGIN
  SELECT profile_id, organization_id INTO v_owner, v_org FROM expense_claims WHERE id = NEW.claim_id;
  IF NEW.review_status IS DISTINCT FROM OLD.review_status THEN
    v_action := CASE NEW.review_status
      WHEN 'approved' THEN 'approved' WHEN 'queried' THEN 'queried' WHEN 'rejected' THEN 'rejected'
      ELSE CASE WHEN OLD.review_status = 'queried' AND NEW.responded_at IS DISTINCT FROM OLD.responded_at
                THEN 'responded' ELSE 'reopened' END END;
    v_remark := CASE WHEN v_action = 'responded' THEN NEW.response
                     WHEN v_action IN ('queried', 'rejected') THEN NEW.review_remark END;
  ELSIF OLD.review_status = 'queried'
        AND (NEW.amount, NEW.description, NEW.expense_date, NEW.category, NEW.client_id, NEW.job_id, NEW.receipt_path)
            IS DISTINCT FROM (OLD.amount, OLD.description, OLD.expense_date, OLD.category, OLD.client_id, OLD.job_id, OLD.receipt_path) THEN
    v_action := 'corrected';
  END IF;
  IF v_action IS NULL OR v_org IS NULL THEN RETURN NULL; END IF;
  v_actor := COALESCE(v_actor, CASE WHEN v_action IN ('approved', 'queried', 'rejected') THEN NEW.reviewed_by END, v_owner);
  INSERT INTO expense_line_events (organization_id, line_id, claim_id, profile_id, action, scope, from_status, to_status,
                                   remark, actor_id, actor_name, line_before, line_after)
  VALUES (v_org, NEW.id, NEW.claim_id, v_owner, v_action,
          COALESCE(NULLIF(current_setting('app.expense_review_scope', true), ''), 'line'),
          OLD.review_status, NEW.review_status, v_remark, v_actor,
          (SELECT full_name FROM profiles WHERE id = v_actor),
          expense_line_snapshot(OLD), expense_line_snapshot(NEW));
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION log_expense_line_event() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_expense_line_events ON expense_claim_lines;
CREATE TRIGGER trg_expense_line_events AFTER UPDATE ON expense_claim_lines
  FOR EACH ROW EXECUTE FUNCTION log_expense_line_event();

-- ---- 7. settle the claim header once every line is decided ---------------------------------------
CREATE OR REPLACE FUNCTION expense_claim_settle(p_claim UUID, p_actor UUID)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_open INT; v_ok INT; v_status TEXT;
BEGIN
  SELECT count(*) FILTER (WHERE review_status IN ('pending', 'queried')),
         count(*) FILTER (WHERE review_status = 'approved')
    INTO v_open, v_ok FROM expense_claim_lines WHERE claim_id = p_claim;
  SELECT status INTO v_status FROM expense_claims WHERE id = p_claim;
  IF v_status <> 'submitted' OR v_open > 0 THEN RETURN v_status; END IF;
  v_status := CASE WHEN v_ok > 0 THEN 'approved' ELSE 'rejected' END;
  UPDATE expense_claims SET status = v_status, approved_by = p_actor, approved_at = now() WHERE id = p_claim;
  RETURN v_status;
END;
$$;
REVOKE ALL ON FUNCTION expense_claim_settle(uuid, uuid) FROM PUBLIC, anon, authenticated;

-- ---- 8. RPCs ------------------------------------------------------------------------------------------
-- One expense. Approve / query / reject a PENDING line; reject also a queried one.
CREATE OR REPLACE FUNCTION expense_review_line(p_line UUID, p_action TEXT, p_remark TEXT DEFAULT NULL)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_me     UUID := auth_profile_id();
  v_org    UUID := auth_org_id();
  v_remark TEXT := btrim(COALESCE(p_remark, ''));
  l        expense_claim_lines%ROWTYPE;
  c        expense_claims%ROWTYPE;
  v_new    TEXT;
  v_claim  TEXT;
BEGIN
  IF v_me IS NULL THEN RAISE EXCEPTION 'Not signed in.' USING ERRCODE = '42501'; END IF;
  IF p_action IS NULL OR p_action NOT IN ('approve', 'query', 'reject') THEN
    RAISE EXCEPTION 'Unknown review action.' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO l FROM expense_claim_lines WHERE id = p_line;
  IF NOT FOUND THEN RAISE EXCEPTION 'Expense not found.' USING ERRCODE = 'P0002'; END IF;
  -- lock the claim first (same order as expense_review_claim), then the line
  SELECT * INTO c FROM expense_claims WHERE id = l.claim_id AND organization_id = v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Expense not found.' USING ERRCODE = 'P0002'; END IF;
  SELECT * INTO l FROM expense_claim_lines WHERE id = p_line FOR UPDATE;
  IF NOT approval_can_decide(c.profile_id) THEN
    RAISE EXCEPTION 'You cannot decide this expense claim.' USING ERRCODE = '42501';
  END IF;
  IF c.status <> 'submitted' THEN
    RAISE EXCEPTION 'This claim is not waiting for approval.' USING ERRCODE = '40001';
  END IF;
  IF NOT (l.review_status = 'pending' OR (p_action = 'reject' AND l.review_status = 'queried')) THEN
    RAISE EXCEPTION 'This expense is already % - refresh to see the latest status.', l.review_status USING ERRCODE = '40001';
  END IF;
  IF p_action <> 'approve' AND length(v_remark) < 3 THEN
    RAISE EXCEPTION '% needs a remark.', CASE p_action WHEN 'query' THEN 'A query' ELSE 'A rejection' END USING ERRCODE = '22023';
  END IF;
  v_new := CASE p_action WHEN 'approve' THEN 'approved' WHEN 'query' THEN 'queried' ELSE 'rejected' END;
  PERFORM set_config('app.expense_review_scope', 'line', true);
  UPDATE expense_claim_lines
     SET review_status = v_new,
         review_remark = CASE WHEN p_action = 'approve' THEN review_remark ELSE v_remark END,
         reviewed_by = v_me, reviewed_at = now()
   WHERE id = p_line;
  v_claim := expense_claim_settle(c.id, v_me);
  RETURN jsonb_build_object('line_status', v_new, 'claim_status', v_claim,
                            'review_state', expense_claim_review_state(c.id));
END;
$$;
REVOKE ALL ON FUNCTION expense_review_line(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION expense_review_line(uuid, text, text) TO authenticated;

-- The employee answers a query; the line is pending again.
CREATE OR REPLACE FUNCTION expense_respond_line(p_line UUID, p_response TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_me   UUID := auth_profile_id();
  v_org  UUID := auth_org_id();
  v_resp TEXT := btrim(COALESCE(p_response, ''));
  l      expense_claim_lines%ROWTYPE;
  c      expense_claims%ROWTYPE;
BEGIN
  IF v_me IS NULL THEN RAISE EXCEPTION 'Not signed in.' USING ERRCODE = '42501'; END IF;
  SELECT * INTO l FROM expense_claim_lines WHERE id = p_line;
  IF NOT FOUND THEN RAISE EXCEPTION 'Expense not found.' USING ERRCODE = 'P0002'; END IF;
  SELECT * INTO c FROM expense_claims WHERE id = l.claim_id AND organization_id = v_org FOR UPDATE;
  IF NOT FOUND OR c.profile_id <> v_me THEN
    RAISE EXCEPTION 'Only the employee who claimed this expense can answer its query.' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO l FROM expense_claim_lines WHERE id = p_line FOR UPDATE;
  IF c.status <> 'submitted' OR l.review_status <> 'queried' THEN
    RAISE EXCEPTION 'This expense has no open query.' USING ERRCODE = '40001';
  END IF;
  IF length(v_resp) < 2 THEN
    RAISE EXCEPTION 'Write a reply to the query.' USING ERRCODE = '22023';
  END IF;
  UPDATE expense_claim_lines SET review_status = 'pending', response = v_resp, responded_at = now() WHERE id = p_line;
  RETURN jsonb_build_object('line_status', 'pending', 'review_state', expense_claim_review_state(c.id));
END;
$$;
REVOKE ALL ON FUNCTION expense_respond_line(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION expense_respond_line(uuid, text) TO authenticated;

-- The whole submission (the existing action). Already-decided lines keep their decision.
CREATE OR REPLACE FUNCTION expense_review_claim(p_claim UUID, p_action TEXT, p_remark TEXT DEFAULT NULL)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_me     UUID := auth_profile_id();
  v_org    UUID := auth_org_id();
  v_remark TEXT := btrim(COALESCE(p_remark, ''));
  c        expense_claims%ROWTYPE;
  v_n      INT;
  v_claim  TEXT;
BEGIN
  IF v_me IS NULL THEN RAISE EXCEPTION 'Not signed in.' USING ERRCODE = '42501'; END IF;
  IF p_action IS NULL OR p_action NOT IN ('approve', 'reject') THEN
    RAISE EXCEPTION 'Unknown review action.' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO c FROM expense_claims WHERE id = p_claim AND organization_id = v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Claim not found.' USING ERRCODE = 'P0002'; END IF;
  IF NOT approval_can_decide(c.profile_id) THEN
    RAISE EXCEPTION 'You cannot decide this expense claim.' USING ERRCODE = '42501';
  END IF;
  IF c.status <> 'submitted' THEN
    RAISE EXCEPTION 'This claim is not waiting for approval.' USING ERRCODE = '40001';
  END IF;
  PERFORM 1 FROM expense_claim_lines WHERE claim_id = p_claim ORDER BY id FOR UPDATE;
  PERFORM set_config('app.expense_review_scope', 'claim', true);
  IF p_action = 'approve' THEN
    SELECT count(*) INTO v_n FROM expense_claim_lines WHERE claim_id = p_claim AND review_status = 'queried';
    IF v_n > 0 THEN
      RAISE EXCEPTION '% expense(s) in this claim are queried - wait for the reply, or decide the others one by one.', v_n
        USING ERRCODE = '22023';
    END IF;
    UPDATE expense_claim_lines SET review_status = 'approved', reviewed_by = v_me, reviewed_at = now()
     WHERE claim_id = p_claim AND review_status = 'pending';
  ELSE
    IF length(v_remark) < 3 THEN
      RAISE EXCEPTION 'A rejection needs a remark.' USING ERRCODE = '22023';
    END IF;
    UPDATE expense_claim_lines SET review_status = 'rejected', review_remark = v_remark, reviewed_by = v_me, reviewed_at = now()
     WHERE claim_id = p_claim AND review_status IN ('pending', 'queried');
  END IF;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF p_action = 'reject' THEN PERFORM set_config('app.approval_reason', v_remark, true); END IF;
  v_claim := expense_claim_settle(p_claim, v_me);
  PERFORM set_config('app.approval_reason', '', true);
  RETURN jsonb_build_object('lines', v_n, 'claim_status', v_claim, 'review_state', expense_claim_review_state(p_claim));
END;
$$;
REVOKE ALL ON FUNCTION expense_review_claim(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION expense_review_claim(uuid, text, text) TO authenticated;

-- ---- 9. claim header guard (064 body + line rules for direct decisions) -----------------------------
CREATE OR REPLACE FUNCTION guard_expense_claim()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
DECLARE
  v_me UUID := auth_profile_id();
  v_fixed BOOLEAN;
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') THEN RETURN NEW; END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'draft' OR NEW.submitted_at IS NOT NULL OR NEW.approved_by IS NOT NULL
       OR NEW.approved_at IS NOT NULL OR NEW.paid_by IS NOT NULL OR NEW.paid_at IS NOT NULL
       OR NEW.payroll_month IS NOT NULL OR NEW.payslip_id IS NOT NULL
       OR NEW.included_at IS NOT NULL OR NEW.included_by IS NOT NULL THEN
      RAISE EXCEPTION 'A new claim starts as a draft.' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;
  IF NEW.profile_id IS DISTINCT FROM OLD.profile_id OR NEW.organization_id IS DISTINCT FROM OLD.organization_id
     OR NEW.claim_month IS DISTINCT FROM OLD.claim_month THEN
    RAISE EXCEPTION 'That change to a claim is not allowed.' USING ERRCODE = '42501';
  END IF;
  -- review_state is kept by trigger only
  NEW.review_state := OLD.review_state;
  v_fixed := NEW.paid_by IS NOT DISTINCT FROM OLD.paid_by AND NEW.paid_at IS NOT DISTINCT FROM OLD.paid_at
         AND NEW.payroll_month IS NOT DISTINCT FROM OLD.payroll_month AND NEW.payslip_id IS NOT DISTINCT FROM OLD.payslip_id
         AND NEW.included_at IS NOT DISTINCT FROM OLD.included_at AND NEW.included_by IS NOT DISTINCT FROM OLD.included_by;

  -- owner: edit a draft, submit it
  IF OLD.profile_id = v_me AND OLD.status = 'draft' AND NEW.status IN ('draft', 'submitted') AND v_fixed
     AND NEW.approved_by IS NOT DISTINCT FROM OLD.approved_by AND NEW.approved_at IS NOT DISTINCT FROM OLD.approved_at THEN
    RETURN NEW;
  END IF;
  -- approver deciding the whole claim directly (older app builds; the app uses
  -- expense_review_claim): Partner, or AM / Manager above the owner; never their own
  IF OLD.status = 'submitted' AND NEW.status IN ('approved', 'rejected')
     AND approval_can_decide(OLD.profile_id) AND NEW.approved_by = v_me AND v_fixed
     AND NEW.submitted_at IS NOT DISTINCT FROM OLD.submitted_at THEN
    IF NEW.status = 'approved' AND EXISTS (SELECT 1 FROM expense_claim_lines WHERE claim_id = OLD.id AND review_status = 'queried') THEN
      RAISE EXCEPTION 'An expense in this claim is queried - decide the expenses one by one.' USING ERRCODE = '22023';
    END IF;
    RETURN NEW;
  END IF;
  RAISE EXCEPTION 'That claim status change is not allowed.' USING ERRCODE = '42501';
END;
$$;
REVOKE ALL ON FUNCTION guard_expense_claim() FROM PUBLIC, anon, authenticated;

-- A direct header decision is applied to the lines that were still open.
CREATE OR REPLACE FUNCTION cascade_expense_claim_decision()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF OLD.status = 'submitted' AND NEW.status IN ('approved', 'rejected') THEN
    PERFORM set_config('app.expense_review_scope', 'claim', true);
    IF NEW.status = 'approved' THEN
      UPDATE expense_claim_lines SET review_status = 'approved', reviewed_by = NEW.approved_by, reviewed_at = COALESCE(NEW.approved_at, now())
       WHERE claim_id = NEW.id AND review_status = 'pending';
    ELSE
      UPDATE expense_claim_lines SET review_status = 'rejected', reviewed_by = NEW.approved_by, reviewed_at = COALESCE(NEW.approved_at, now()),
             review_remark = COALESCE(review_remark, NULLIF(current_setting('app.approval_reason', true), ''))
       WHERE claim_id = NEW.id AND review_status IN ('pending', 'queried');
    END IF;
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION cascade_expense_claim_decision() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_cascade_expense_claim_decision ON expense_claims;
CREATE TRIGGER trg_cascade_expense_claim_decision AFTER UPDATE OF status ON expense_claims
  FOR EACH ROW EXECUTE FUNCTION cascade_expense_claim_decision();

-- ---- 10. payroll reimburses approved lines only (064 body, one filter added) ------------------------
CREATE OR REPLACE FUNCTION finalize_payroll(p_profile UUID, p_month DATE)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_org   UUID := auth_org_id();
  v_me    UUID := auth_profile_id();
  v_month DATE := date_trunc('month', p_month)::date;
  v_row   employee_payslip_components%ROWTYPE;
  v_ids   UUID[];
  v_total NUMERIC(12,2);
BEGIN
  IF NOT auth_is_partner() THEN
    RAISE EXCEPTION 'Only Partners can finalise payroll.' USING ERRCODE = '42501';
  END IF;
  IF p_month IS NULL OR v_month > date_trunc('month', now() AT TIME ZONE 'Asia/Kolkata')::date THEN
    RAISE EXCEPTION 'Payroll cannot be finalised for a future month.' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM profiles WHERE id = p_profile AND organization_id = v_org) THEN
    RAISE EXCEPTION 'Employee not found.' USING ERRCODE = '42501';
  END IF;

  INSERT INTO employee_payslip_components (organization_id, profile_id, salary_month, created_by, updated_by)
  VALUES (v_org, p_profile, v_month, v_me, v_me)
  ON CONFLICT (profile_id, salary_month) DO NOTHING;

  SELECT * INTO v_row FROM employee_payslip_components
   WHERE profile_id = p_profile AND salary_month = v_month AND organization_id = v_org
   FOR UPDATE;
  IF v_row.finalized_at IS NOT NULL THEN
    RAISE EXCEPTION 'Payroll for this month is already finalised.' USING ERRCODE = '23505';
  END IF;

  SELECT array_agg(id) INTO v_ids FROM (
    SELECT c.id FROM expense_claims c
     WHERE c.organization_id = v_org AND c.profile_id = p_profile
       AND c.status = 'approved' AND c.payslip_id IS NULL
       AND c.claim_month <= to_char(v_month, 'YYYY-MM')
     FOR UPDATE
  ) s;

  -- 074: only the expenses that were approved are reimbursed
  SELECT COALESCE(sum(l.amount), 0) INTO v_total
    FROM expense_claim_lines l WHERE l.claim_id = ANY (COALESCE(v_ids, '{}')) AND l.review_status = 'approved';

  UPDATE expense_claims
     SET status = 'included_in_payroll', payroll_month = v_month, payslip_id = v_row.id,
         included_at = now(), included_by = v_me
   WHERE id = ANY (COALESCE(v_ids, '{}'));

  UPDATE employee_payslip_components
     SET expense_reimbursement = v_total, finalized_at = now(), finalized_by = v_me,
         updated_at = now(), updated_by = v_me
   WHERE id = v_row.id;

  RETURN jsonb_build_object('payslip_id', v_row.id, 'expense_reimbursement', v_total,
                            'claim_ids', to_jsonb(COALESCE(v_ids, '{}')));
END;
$$;
REVOKE ALL ON FUNCTION finalize_payroll(uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION finalize_payroll(uuid, date) TO authenticated;

-- ---- 11. realtime ------------------------------------------------------------------------------------
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime')
     AND NOT EXISTS (SELECT 1 FROM pg_publication_tables
                      WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'expense_line_events') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.expense_line_events;
  END IF;
END $$;

COMMIT;
