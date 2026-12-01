-- ==============================================================================
-- 062: EDIT / DELETE EXPENSE CLAIM LINES, AND SEVERAL CLAIMS PER MONTH
-- ==============================================================================
-- 1. Edit / delete lines (owner, draft claims only)
--    Until now expense_claim_lines had SELECT (005/028) and INSERT (036)
--    policies only, so with RLS on, a line could never be changed or removed
--    once added.
--
--    This adds UPDATE and DELETE with exactly the same rule as INSERT (036):
--    the claim belongs to the signed-in user and is still a 'draft'. Once a
--    claim is submitted, approved, rejected or paid its lines are fixed - an
--    approved claim's amounts flow into the payslip as Reimbursements, so they
--    must not change after the approver has seen them.
--
--    WITH CHECK repeats the rule, so a line cannot be moved onto someone
--    else's claim or onto a non-draft claim.
--
-- 2. Several claims per month
--    001 allowed one expense_claims row per employee per month
--    (uq_profile_month_claim UNIQUE (profile_id, claim_month)). Once that
--    claim was submitted or approved the employee could not claim anything
--    else until the next month ("This month's claim has already been
--    approved").
--
--    This drops that constraint, so an employee can submit a new claim in the
--    same month after the earlier one has been sent. At most one claim per
--    employee per month may be an open draft: the app adds expenses to that
--    draft, and the partial unique index below stops a second draft being
--    created (for example from two browser tabs at once). Payslip
--    reimbursements already add up every approved or paid claim of the month.
--
-- Claim headers are otherwise unchanged: guard_expense_claim() (056) still
-- governs status changes.
-- Re-runnable. Apply with: supabase db query --linked -f <this file>
-- ==============================================================================

-- 1. Edit / delete lines -------------------------------------------------------
DROP POLICY IF EXISTS expense_claim_lines_update ON expense_claim_lines;
CREATE POLICY expense_claim_lines_update ON expense_claim_lines FOR UPDATE TO authenticated
  USING (claim_id IN (SELECT id FROM expense_claims
                       WHERE organization_id = auth_org_id() AND profile_id = auth_profile_id()
                         AND status = 'draft'))
  WITH CHECK (claim_id IN (SELECT id FROM expense_claims
                            WHERE organization_id = auth_org_id() AND profile_id = auth_profile_id()
                              AND status = 'draft'));

DROP POLICY IF EXISTS expense_claim_lines_delete ON expense_claim_lines;
CREATE POLICY expense_claim_lines_delete ON expense_claim_lines FOR DELETE TO authenticated
  USING (claim_id IN (SELECT id FROM expense_claims
                       WHERE organization_id = auth_org_id() AND profile_id = auth_profile_id()
                         AND status = 'draft'));

-- 2. Several claims per month --------------------------------------------------
ALTER TABLE expense_claims DROP CONSTRAINT IF EXISTS uq_profile_month_claim;

CREATE UNIQUE INDEX IF NOT EXISTS uq_expense_claims_one_draft_per_month
  ON expense_claims (profile_id, claim_month)
  WHERE status = 'draft';
