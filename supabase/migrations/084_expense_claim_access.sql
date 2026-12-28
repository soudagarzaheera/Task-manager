-- ==============================================================================
-- 084: EXPENSE CLAIMS - VISIBLE TO THE RESPONSIBLE AM / MANAGER AND PARTNERS ONLY
-- ==============================================================================
-- Problem: expense_claims_select (056 / 064) kept a branch from the old "mark
-- paid" step: every Assistant Manager and above, and "accounts" profiles, could
-- read every approved / paid / included claim of anyone in their company. So an
-- AM saw claims (with lines, receipts and exports) of another AM's employees.
--
-- Who may read a claim now (expense_can_view), whatever its status:
--   * its owner;
--   * a Partner: every claim of the organization, all companies;
--   * a Manager: everyone below them in the reporting line, any depth
--     (approval_is_under, 056 - profiles.reports_to);
--   * an Assistant Manager: only employees ASSIGNED to them, i.e. they are the
--     nearest Assistant Manager / Manager above the employee (the "Assigned AM"
--     the app shows, assignedApproverOf()). When one AM reports to another, the
--     upper AM sees the lower AM's own claims, not those of the lower AM's people;
--   * nobody else. Having decided or paid a claim in the past, or being an
--     "accounts" profile, no longer gives access by itself.
-- It follows the current reporting line: reassigning an employee moves access to
-- all their claims to the new AM at once.
--
-- Applied to: expense_claims (read, update), expense_claim_lines and the receipt
-- files (both already inherit expense_claims RLS - 028 / 064), expense_line_events,
-- the expense_claim rows of approval_events, and the review RPCs (so a claim one
-- may not see cannot be decided by passing its id). expense_claim_review_state()
-- answered for any claim id; it is internal now.
--
-- Unchanged: submission, guards, who decides otherwise (approval_can_decide),
-- payroll, amounts, reporting lines, and timesheet / leave / budget access.
-- No data is changed. Depends on 056, 064, 074. Re-runnable. Apply with:
--   supabase db query --linked -f supabase/migrations/084_expense_claim_access.sql
-- Tests: supabase/tests/084_expense_claim_access/
-- ==============================================================================

BEGIN;

-- ---- 1. rules ---------------------------------------------------------------------
-- The nearest Assistant Manager / Manager above p_owner; NULL when a Partner (or
-- nobody) comes first. Same as assignedApproverOf() in index.html.
CREATE OR REPLACE FUNCTION expense_assigned_approver(p_owner UUID)
RETURNS UUID LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  WITH RECURSIVE chain(id, depth) AS (
    SELECT p.reports_to, 1 FROM profiles p WHERE p.id = p_owner
    UNION ALL
    SELECT p.reports_to, c.depth + 1
      FROM chain c JOIN profiles p ON p.id = c.id
     WHERE c.id IS NOT NULL AND c.depth < 20 AND profile_rank(c.id) < 60
  )
  SELECT id FROM chain WHERE id IS NOT NULL AND profile_rank(id) BETWEEN 60 AND 89 ORDER BY depth LIMIT 1;
$$;
REVOKE ALL ON FUNCTION expense_assigned_approver(uuid) FROM PUBLIC, anon, authenticated;

-- May the signed-in user read expense claims owned by p_owner?
CREATE OR REPLACE FUNCTION expense_can_view(p_owner UUID)
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT COALESCE(auth_profile_id() IS NOT NULL
     AND EXISTS (SELECT 1 FROM profiles p WHERE p.id = p_owner AND p.organization_id = auth_org_id())
     AND CASE
       WHEN p_owner = auth_profile_id() THEN true
       WHEN auth_rank() >= 90 THEN true
       WHEN auth_rank() >= 70 THEN approval_is_under(p_owner, auth_profile_id())
       WHEN auth_rank() >= 60 THEN expense_assigned_approver(p_owner) = auth_profile_id()
       ELSE false END, false);
$$;

-- ... and approve / query / reject them? The existing rule, for claims one may see.
CREATE OR REPLACE FUNCTION expense_can_decide(p_owner UUID)
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT approval_can_decide(p_owner) AND expense_can_view(p_owner);
$$;
REVOKE ALL ON FUNCTION expense_can_view(uuid), expense_can_decide(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION expense_can_view(uuid), expense_can_decide(uuid) TO authenticated;

-- ---- 2. claims --------------------------------------------------------------------
DROP POLICY IF EXISTS expense_claims_select ON expense_claims;
CREATE POLICY expense_claims_select ON expense_claims FOR SELECT TO authenticated
  USING (organization_id = auth_org_id() AND (profile_id = auth_profile_id() OR expense_can_view(profile_id)));

-- What a permitted user may change is still decided by guard_expense_claim().
DROP POLICY IF EXISTS expense_claims_update ON expense_claims;
CREATE POLICY expense_claims_update ON expense_claims FOR UPDATE TO authenticated
  USING (organization_id = auth_org_id() AND (profile_id = auth_profile_id() OR expense_can_decide(profile_id)))
  WITH CHECK (organization_id = auth_org_id());

-- Lines follow their claim (028), restated so the rule does not depend on history.
DROP POLICY IF EXISTS expense_claim_lines_select ON expense_claim_lines;
CREATE POLICY expense_claim_lines_select ON expense_claim_lines FOR SELECT TO authenticated
  USING (claim_id IN (SELECT id FROM expense_claims));   -- expense_claims RLS applies

-- ---- 3. history -------------------------------------------------------------------
DROP POLICY IF EXISTS expense_line_events_select ON expense_line_events;
CREATE POLICY expense_line_events_select ON expense_line_events FOR SELECT TO authenticated
  USING (organization_id = auth_org_id() AND (profile_id = auth_profile_id() OR expense_can_view(profile_id)));

-- 056 policy; only the expense_claim rows change.
DROP POLICY IF EXISTS approval_events_select ON approval_events;
CREATE POLICY approval_events_select ON approval_events FOR SELECT TO authenticated
  USING (organization_id = auth_org_id() AND (
    employee_id = auth_profile_id()
    OR CASE WHEN request_type = 'expense_claim' THEN expense_can_view(employee_id)
            ELSE actor_id = auth_profile_id() OR approval_can_view(employee_id) END));

-- ---- 4. functions -----------------------------------------------------------------
-- Used only inside the triggers and RPCs of 074, which run as the owner.
REVOKE ALL ON FUNCTION expense_claim_review_state(uuid) FROM PUBLIC, anon, authenticated;

-- 074 bodies with one change: expense_can_decide() instead of approval_can_decide().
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
  IF NOT expense_can_decide(c.profile_id) THEN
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
  IF NOT expense_can_decide(c.profile_id) THEN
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

COMMIT;
