-- Minimal stand-ins for the tables / helpers 078 builds on (009, 028, 052, 064, 074).
CREATE ROLE authenticated NOLOGIN; CREATE ROLE anon NOLOGIN;
CREATE SCHEMA auth;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('test.uid', true), '')::uuid $$;
GRANT USAGE ON SCHEMA auth, public TO authenticated;
CREATE TABLE organizations (id uuid PRIMARY KEY);
CREATE TABLE profiles (id uuid PRIMARY KEY, organization_id uuid, auth_user_id uuid, role text, full_name text, UNIQUE (organization_id, id));
CREATE FUNCTION auth_profile_id() RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER AS $$ SELECT id FROM public.profiles WHERE auth_user_id = auth.uid() $$;
CREATE FUNCTION auth_org_id() RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER AS $$ SELECT organization_id FROM public.profiles WHERE auth_user_id = auth.uid() $$;
CREATE FUNCTION auth_is_partner() RETURNS bool LANGUAGE sql STABLE SECURITY DEFINER AS $$ SELECT role = 'partner' FROM public.profiles WHERE auth_user_id = auth.uid() $$;

CREATE TABLE employee_salary_history (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(), organization_id UUID NOT NULL, profile_id UUID NOT NULL,
  company_id UUID, monthly_ctc NUMERIC(12,2) NOT NULL CHECK (monthly_ctc >= 0), effective_from DATE NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(), created_by UUID, UNIQUE (profile_id, effective_from));

CREATE TABLE employee_payslip_components (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(), organization_id UUID NOT NULL, profile_id UUID NOT NULL, salary_month DATE NOT NULL,
  basic NUMERIC(12,2), sa NUMERIC(12,2), la NUMERIC(12,2), ca NUMERIC(12,2), hra NUMERIC(12,2),
  tds NUMERIC(12,2), pf NUMERIC(12,2), pt NUMERIC(12,2), other_deductions NUMERIC(12,2), other_deduction_remark TEXT, payment_date DATE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(), created_by UUID, updated_at TIMESTAMPTZ NOT NULL DEFAULT now(), updated_by UUID,
  expense_reimbursement NUMERIC(12,2) NOT NULL DEFAULT 0, finalized_at TIMESTAMPTZ, finalized_by UUID,
  UNIQUE (profile_id, salary_month));

CREATE TABLE expense_claims (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id uuid, profile_id uuid, status text, claim_month text,
  payroll_month date, payslip_id uuid, included_at timestamptz, included_by uuid);
CREATE TABLE expense_claim_lines (claim_id uuid, amount numeric, review_status text);

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO authenticated;
