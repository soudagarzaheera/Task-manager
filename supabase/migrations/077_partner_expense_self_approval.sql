-- ==============================================================================
-- 077: PARTNER EXPENSE CLAIMS - AUTOMATIC SELF-APPROVAL ON SUBMISSION
-- ==============================================================================
-- Inspected first:
--   * Submission: the owner moves their claim draft -> submitted (guard
--     expense_claim, 064 / 074). Deciders come from approval_can_decide (056):
--     never yourself; a Partner decides any NON-partner; an AM / Manager the
--     people under them. A Partner's own claim therefore had no possible
--     approver and stayed 'submitted' (Pending) for ever.
--   * Lines (074): review_status pending | queried | approved | rejected. When
--     the claim header goes submitted -> approved, cascade_expense_claim_decision()
--     approves every pending line; log_expense_line_event() writes one
--     expense_line_events row per line; approval_events_claims() (064) writes
--     ONE approval_events row per header status change, with the reason from
--     the 'app.approval_reason' setting.
--
-- Changes:
--   1. trg_expense_claim_partner_self_approval: when a claim moves draft ->
--      submitted and its owner is, in the database, an active Partner
--      (profiles.role = 'partner' - never a value sent by the app), the claim is
--      approved in the same transaction: status 'approved', approved_by = the
--      Partner, approved_at = now(), approval_source 'partner_self_approval'.
--      Every line is approved by the existing cascade. History: approval_events
--      'submitted' then 'approved' (reason "System - Partner Self-Approval"),
--      and one 'approved' expense_line_events row per line with that remark.
--      A claim is approved once: only the draft -> submitted move triggers it
--      and the approval runs only while the claim is still 'submitted'.
--   2. expense_claims.approval_source: NULL for decisions by an approver,
--      'partner_self_approval' for the above. Written only by the database.
--   3. Partner claims already waiting in 'submitted' (nobody could approve
--      them) are approved the same way.
--
-- Unchanged: every non-Partner claim (Manager, AM, Senior Executive, Accounts,
-- Senior Associate, Associate, Trainee) still goes to its approvers;
-- approval_can_decide, query / reject / line-item review, payroll.
--
-- Depends on 056, 064, 074. Re-runnable. Apply with:
--   supabase db query --linked -f supabase/migrations/077_partner_expense_self_approval.sql
-- Tests: supabase/tests/077_partner_expense_self_approval/
-- ==============================================================================

BEGIN;

-- ---- 1. approval source -----------------------------------------------------------------
ALTER TABLE expense_claims ADD COLUMN IF NOT EXISTS approval_source TEXT;
ALTER TABLE expense_claims DROP CONSTRAINT IF EXISTS chk_expense_claims_approval_source;
ALTER TABLE expense_claims ADD CONSTRAINT chk_expense_claims_approval_source
  CHECK (approval_source IS NULL OR approval_source = 'partner_self_approval');

-- API callers never write it (runs as the caller, like guard_expense_claim)
CREATE OR REPLACE FUNCTION guard_expense_claim_approval_source()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') THEN RETURN NEW; END IF;
  IF (TG_OP = 'INSERT' AND NEW.approval_source IS NOT NULL)
     OR (TG_OP = 'UPDATE' AND NEW.approval_source IS DISTINCT FROM OLD.approval_source) THEN
    RAISE EXCEPTION 'The approval source of a claim is set by the system only.' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION guard_expense_claim_approval_source() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_guard_expense_claim_approval_source ON expense_claims;
CREATE TRIGGER trg_guard_expense_claim_approval_source BEFORE INSERT OR UPDATE ON expense_claims
  FOR EACH ROW EXECUTE FUNCTION guard_expense_claim_approval_source();

-- ---- 2. line history: an approval may carry a system remark (074 body + one line) -------------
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
                     WHEN v_action IN ('queried', 'rejected') THEN NEW.review_remark
                     -- 077: e.g. "System - Partner Self-Approval"
                     WHEN v_action = 'approved' THEN NULLIF(current_setting('app.expense_review_note', true), '') END;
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

-- ---- 3. self-approval ---------------------------------------------------------------------
-- Approve one submitted claim of an active Partner. Returns true when it did.
CREATE OR REPLACE FUNCTION expense_claim_partner_self_approve(p_claim UUID)
RETURNS BOOLEAN LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  c  expense_claims%ROWTYPE;
  v_n INT;
BEGIN
  SELECT * INTO c FROM expense_claims WHERE id = p_claim FOR UPDATE;
  IF NOT FOUND OR c.status <> 'submitted' THEN RETURN false; END IF;
  IF NOT EXISTS (SELECT 1 FROM profiles p
                  WHERE p.id = c.profile_id AND p.organization_id = c.organization_id
                    AND p.role = 'partner' AND p.is_active AND p.deleted_at IS NULL) THEN
    RETURN false;
  END IF;
  PERFORM set_config('app.approval_reason', 'System – Partner Self-Approval', true);
  PERFORM set_config('app.expense_review_note', 'System – Partner Self-Approval', true);
  -- header -> approved; cascade_expense_claim_decision (074) approves the lines
  UPDATE expense_claims
     SET status = 'approved', approved_by = c.profile_id, approved_at = now(),
         approval_source = 'partner_self_approval'
   WHERE id = p_claim AND status = 'submitted';
  GET DIAGNOSTICS v_n = ROW_COUNT;
  -- lines a cascade could not reach (none expected): approve them too
  UPDATE expense_claim_lines SET review_status = 'approved', reviewed_by = c.profile_id, reviewed_at = now()
   WHERE claim_id = p_claim AND review_status IN ('pending', 'queried');
  PERFORM set_config('app.approval_reason', '', true);
  PERFORM set_config('app.expense_review_note', '', true);
  RETURN v_n > 0;
END;
$$;
REVOKE ALL ON FUNCTION expense_claim_partner_self_approve(uuid) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION expense_claim_partner_self_approval()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  PERFORM expense_claim_partner_self_approve(NEW.id);
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION expense_claim_partner_self_approval() FROM PUBLIC, anon, authenticated;
-- Named to fire after trg_approval_events_claims (so history reads
-- submitted, then approved) and trg_cascade_expense_claim_decision.
DROP TRIGGER IF EXISTS trg_expense_claim_partner_self_approval ON expense_claims;
CREATE TRIGGER trg_expense_claim_partner_self_approval AFTER UPDATE OF status ON expense_claims
  FOR EACH ROW WHEN (OLD.status = 'draft' AND NEW.status = 'submitted')
  EXECUTE FUNCTION expense_claim_partner_self_approval();

-- ---- 4. Partner claims already stuck in 'submitted' ---------------------------------------
SELECT expense_claim_partner_self_approve(c.id)
  FROM expense_claims c
  JOIN profiles p ON p.id = c.profile_id AND p.organization_id = c.organization_id
 WHERE c.status = 'submitted' AND p.role = 'partner' AND p.is_active AND p.deleted_at IS NULL;

COMMIT;
