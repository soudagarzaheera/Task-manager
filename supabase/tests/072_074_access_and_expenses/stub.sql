-- Minimal stand-in for the parts of the real schema 072 / 073 / 074 touch.
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE anon NOLOGIN;
CREATE SCHEMA auth;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('test.uid', true), '')::uuid $$;
GRANT USAGE ON SCHEMA auth TO authenticated, anon;
GRANT USAGE ON SCHEMA public TO authenticated, anon;

CREATE TABLE organizations (id uuid PRIMARY KEY, name text);
CREATE TABLE companies (id uuid PRIMARY KEY, organization_id uuid NOT NULL);
CREATE TABLE profiles (
  id uuid PRIMARY KEY, organization_id uuid NOT NULL REFERENCES organizations(id), auth_user_id uuid,
  role text NOT NULL, is_active boolean NOT NULL DEFAULT true, deleted_at timestamptz, full_name text NOT NULL,
  company_id uuid, reports_to uuid, UNIQUE (organization_id, id));
CREATE TABLE jobs (
  id uuid PRIMARY KEY, organization_id uuid NOT NULL, company_id uuid, job_code text NOT NULL,
  is_overhead boolean NOT NULL DEFAULT false, opened_by uuid);
CREATE TABLE tasks (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id uuid, job_id uuid,
  assigned_to uuid, assigned_by uuid, status text DEFAULT 'todo');
CREATE TABLE timesheet_entries (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id uuid, job_id uuid, profile_id uuid);
CREATE TABLE job_assignments (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id uuid, job_id uuid, profile_id uuid);
CREATE TABLE audit_logs (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id uuid, actor_profile_id uuid,
  action text, entity_type text, entity_id text, old_values jsonb, new_values jsonb);
CREATE TABLE job_closure_settings (organization_id uuid PRIMARY KEY, billing_am_profile_id uuid, updated_by uuid,
  updated_at timestamptz DEFAULT now());
CREATE TABLE expense_claims (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id uuid NOT NULL, profile_id uuid NOT NULL,
  claim_month text NOT NULL, status text NOT NULL DEFAULT 'draft', submitted_at timestamptz,
  approved_by uuid, approved_at timestamptz, paid_by uuid, paid_at timestamptz,
  payroll_month date, payslip_id uuid, included_at timestamptz, included_by uuid);
CREATE TABLE expense_claim_lines (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), claim_id uuid NOT NULL REFERENCES expense_claims(id) ON DELETE CASCADE,
  job_id uuid, client_id uuid, expense_date date NOT NULL DEFAULT current_date, category text NOT NULL DEFAULT 'travel',
  description text NOT NULL DEFAULT 'x', amount numeric(10,2) NOT NULL, receipt_path text, receipt_name text);
CREATE TABLE employee_payslip_components (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id uuid, profile_id uuid, salary_month date,
  expense_reimbursement numeric(12,2) NOT NULL DEFAULT 0, finalized_at timestamptz, finalized_by uuid,
  created_by uuid, updated_by uuid, updated_at timestamptz, UNIQUE (profile_id, salary_month));

CREATE FUNCTION auth_profile_id() RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS
  $$ SELECT id FROM profiles WHERE auth_user_id = auth.uid() LIMIT 1 $$;
CREATE FUNCTION auth_org_id() RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS
  $$ SELECT organization_id FROM profiles WHERE auth_user_id = auth.uid() LIMIT 1 $$;
CREATE FUNCTION auth_company_id() RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS
  $$ SELECT company_id FROM profiles WHERE auth_user_id = auth.uid() AND is_active LIMIT 1 $$;
CREATE FUNCTION role_rank(r text) RETURNS int LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE r WHEN 'partner' THEN 90 WHEN 'manager' THEN 70 WHEN 'assistant_manager' THEN 60
    WHEN 'senior_executive' THEN 50 WHEN 'accounts' THEN 40 WHEN 'senior_associate' THEN 30
    WHEN 'associate' THEN 20 WHEN 'trainee' THEN 10 ELSE 0 END $$;
CREATE FUNCTION auth_rank() RETURNS int LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS
  $$ SELECT role_rank((SELECT role FROM profiles WHERE auth_user_id = auth.uid() AND is_active LIMIT 1)) $$;
CREATE FUNCTION auth_all_companies() RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT auth_rank() >= 90 $$;
CREATE FUNCTION auth_company_ok(p uuid) RETURNS boolean LANGUAGE sql STABLE AS
  $$ SELECT p IS NOT NULL AND (auth_all_companies() OR p = auth_company_id()) $$;
CREATE FUNCTION auth_is_partner() RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT auth_rank() >= 90 $$;
-- 056, simplified: a Partner decides any non-partner; an AM / Manager decides their direct reports.
CREATE FUNCTION approval_can_decide(p_owner uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT auth_profile_id() IS NOT NULL AND p_owner IS DISTINCT FROM auth_profile_id() AND (
    (auth_rank() >= 90 AND (SELECT role_rank(role) FROM profiles WHERE id = p_owner) < 90)
    OR (auth_rank() >= 60 AND (SELECT reports_to FROM profiles WHERE id = p_owner) = auth_profile_id())) $$;
CREATE FUNCTION approval_can_view(p_owner uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT p_owner = auth_profile_id() OR auth_rank() >= 90
      OR (auth_rank() >= 60 AND (SELECT reports_to FROM profiles WHERE id = p_owner) = auth_profile_id()) $$;
-- 051
CREATE FUNCTION auth_task_visible(p_to uuid, p_by uuid) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT p_to = auth_profile_id() OR auth_rank() >= 90 OR (auth_rank() BETWEEN 60 AND 89 AND p_by = auth_profile_id()) $$;

-- placeholder so 074 can replace the body (the trigger exists since 056)
CREATE FUNCTION guard_expense_claim() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
CREATE TRIGGER trg_guard_expense_claim BEFORE INSERT OR UPDATE ON expense_claims FOR EACH ROW EXECUTE FUNCTION guard_expense_claim();

ALTER TABLE jobs ENABLE ROW LEVEL SECURITY;
ALTER TABLE tasks ENABLE ROW LEVEL SECURITY;
ALTER TABLE profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE expense_claims ENABLE ROW LEVEL SECURITY;
ALTER TABLE expense_claim_lines ENABLE ROW LEVEL SECURITY;
ALTER TABLE job_closure_settings ENABLE ROW LEVEL SECURITY;
GRANT SELECT, INSERT, UPDATE, DELETE ON jobs, tasks, profiles, expense_claims, expense_claim_lines TO authenticated;
GRANT SELECT ON job_closure_settings TO authenticated;
CREATE POLICY p_sel ON profiles FOR SELECT TO authenticated USING (organization_id = auth_org_id());
CREATE POLICY jcs_sel ON job_closure_settings FOR SELECT TO authenticated USING (organization_id = auth_org_id());
CREATE POLICY tasks_select ON tasks FOR SELECT TO authenticated
  USING (organization_id = auth_org_id() AND auth_task_visible(assigned_to, assigned_by));
CREATE POLICY tasks_update ON tasks FOR UPDATE TO authenticated
  USING (organization_id = auth_org_id() AND auth_task_visible(assigned_to, assigned_by));
CREATE POLICY claims_select ON expense_claims FOR SELECT TO authenticated
  USING (organization_id = auth_org_id() AND (profile_id = auth_profile_id() OR approval_can_view(profile_id)));
CREATE POLICY claims_insert ON expense_claims FOR INSERT TO authenticated WITH CHECK (profile_id = auth_profile_id());
CREATE POLICY claims_update ON expense_claims FOR UPDATE TO authenticated
  USING (organization_id = auth_org_id() AND (profile_id = auth_profile_id() OR approval_can_decide(profile_id)))
  WITH CHECK (organization_id = auth_org_id());
CREATE POLICY expense_claim_lines_select ON expense_claim_lines FOR SELECT TO authenticated
  USING (claim_id IN (SELECT id FROM expense_claims));
CREATE POLICY expense_claim_lines_insert ON expense_claim_lines FOR INSERT TO authenticated
  WITH CHECK (claim_id IN (SELECT id FROM expense_claims WHERE profile_id = auth_profile_id() AND status = 'draft'));
