-- Minimal stand-in for the parts of the real schema 068 touches.
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE anon NOLOGIN;
CREATE SCHEMA auth;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('test.uid', true), '')::uuid $$;
GRANT USAGE ON SCHEMA auth TO authenticated, anon;
GRANT USAGE ON SCHEMA public TO authenticated, anon;

CREATE TABLE organizations (id uuid PRIMARY KEY, name text);
CREATE TABLE profiles (
  id uuid PRIMARY KEY, organization_id uuid NOT NULL REFERENCES organizations(id), auth_user_id uuid,
  role text NOT NULL, is_active boolean NOT NULL DEFAULT true, deleted_at timestamptz, full_name text NOT NULL,
  UNIQUE (organization_id, id));
CREATE TABLE clients (id uuid PRIMARY KEY, organization_id uuid NOT NULL, name text, UNIQUE (organization_id, id));
CREATE TABLE jobs (
  id uuid PRIMARY KEY, organization_id uuid NOT NULL, client_id uuid, job_code text NOT NULL, title text NOT NULL,
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open','in_progress','under_review','closed')),
  is_overhead boolean NOT NULL DEFAULT false, closing_note text, closed_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now(), UNIQUE (organization_id, id));
CREATE TABLE tasks (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id uuid, job_id uuid, status text);
CREATE TABLE timesheet_entries (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id uuid, job_id uuid, profile_id uuid,
  hours numeric, entry_date date, status text DEFAULT 'draft');
CREATE TABLE audit_logs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id uuid NOT NULL, actor_profile_id uuid,
  action text NOT NULL, entity_type text NOT NULL, entity_id text NOT NULL, old_values jsonb, new_values jsonb,
  ip_address text, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE notif_log (type text, to_ids uuid[], data jsonb);

CREATE FUNCTION auth_profile_id() RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS
  $$ SELECT id FROM profiles WHERE auth_user_id = auth.uid() LIMIT 1 $$;
CREATE FUNCTION auth_org_id() RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS
  $$ SELECT organization_id FROM profiles WHERE auth_user_id = auth.uid() LIMIT 1 $$;
CREATE FUNCTION auth_rank() RETURNS int LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT CASE (SELECT role FROM profiles WHERE auth_user_id = auth.uid() AND is_active LIMIT 1)
    WHEN 'partner' THEN 90 WHEN 'manager' THEN 70 WHEN 'assistant_manager' THEN 60
    WHEN 'senior_executive' THEN 50 WHEN 'accounts' THEN 40 WHEN 'senior_associate' THEN 30
    WHEN 'associate' THEN 20 WHEN 'trainee' THEN 10 ELSE 0 END $$;
CREATE FUNCTION auth_job_visible(p uuid) RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT true $$;
CREATE FUNCTION notif_name(p uuid) RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS
  $$ SELECT full_name FROM profiles WHERE id = p $$;
CREATE FUNCTION notif_enqueue(p_org uuid, p_subject uuid, p_type text, p_rel_table text, p_rel_id uuid, p_key text,
  p_to uuid[], p_cc uuid[], p_data jsonb, p_actor uuid DEFAULT NULL, p_ttl interval DEFAULT '3 days',
  p_allow_inactive boolean DEFAULT false, p_cc_include_actor boolean DEFAULT false)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = public AS
  $$ INSERT INTO notif_log VALUES (p_type, p_to, p_data) $$;

-- existing access, as in 028/032 (simplified to the organization)
ALTER TABLE jobs ENABLE ROW LEVEL SECURITY;
ALTER TABLE profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE timesheet_entries ENABLE ROW LEVEL SECURITY;
ALTER TABLE audit_logs ENABLE ROW LEVEL SECURITY;
GRANT SELECT, INSERT, UPDATE, DELETE ON jobs, profiles, timesheet_entries, tasks, clients TO authenticated;
CREATE POLICY p_sel ON profiles FOR SELECT TO authenticated USING (organization_id = auth_org_id());
CREATE POLICY jobs_select ON jobs FOR SELECT TO authenticated USING (organization_id = auth_org_id());
CREATE POLICY jobs_insert ON jobs FOR INSERT TO authenticated WITH CHECK (organization_id = auth_org_id() AND auth_rank() >= 60);
CREATE POLICY jobs_update ON jobs FOR UPDATE TO authenticated
  USING (organization_id = auth_org_id() AND auth_rank() >= 60) WITH CHECK (organization_id = auth_org_id() AND auth_rank() >= 60);
CREATE POLICY ts_all ON timesheet_entries FOR ALL TO authenticated
  USING (organization_id = auth_org_id()) WITH CHECK (profile_id = auth_profile_id());
