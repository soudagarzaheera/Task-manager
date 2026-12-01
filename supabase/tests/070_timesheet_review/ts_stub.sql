-- Minimal stand-in for what 070 builds on (001/036/056/057 shapes).
CREATE ROLE authenticated NOLOGIN; CREATE ROLE anon NOLOGIN;
CREATE SCHEMA auth;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('test.uid', true), '')::uuid $$;
GRANT USAGE ON SCHEMA auth, public TO authenticated;

CREATE TABLE organizations (id uuid PRIMARY KEY);
CREATE TABLE profiles (id uuid PRIMARY KEY, organization_id uuid, auth_user_id uuid, role text, reports_to uuid,
  is_active bool DEFAULT true, full_name text, UNIQUE (organization_id, id));
CREATE TABLE jobs (id uuid PRIMARY KEY, organization_id uuid, job_code text, status text DEFAULT 'open');
CREATE TABLE tasks (id uuid PRIMARY KEY, organization_id uuid, title text);
CREATE TABLE timesheet_entries (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(), organization_id UUID NOT NULL, profile_id UUID NOT NULL,
  job_id UUID NOT NULL, task_id UUID, week_start_date DATE NOT NULL, entry_date DATE NOT NULL,
  day_index INTEGER NOT NULL, hours NUMERIC(5,2) NOT NULL CHECK (hours > 0 AND hours <= 24),
  narration TEXT NOT NULL DEFAULT '',
  status TEXT NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'pending', 'approved', 'queried')),
  query_reason TEXT DEFAULT '', approved_by UUID, approved_at TIMESTAMPTZ, decided_by UUID, decided_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(), updated_at TIMESTAMPTZ NOT NULL DEFAULT now());
CREATE TABLE timesheet_day_queries (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(), organization_id UUID NOT NULL, profile_id UUID NOT NULL,
  work_date DATE NOT NULL, week_start_date DATE NOT NULL, round INTEGER NOT NULL,
  status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'responded', 'resubmitted', 'closed')),
  raised_by UUID, raised_at TIMESTAMPTZ NOT NULL DEFAULT now(), reason TEXT NOT NULL,
  original_entries JSONB NOT NULL DEFAULT '[]'::jsonb, response TEXT, responded_at TIMESTAMPTZ,
  resubmitted_at TIMESTAMPTZ, resubmitted_entries JSONB,
  resolution TEXT CHECK (resolution IN ('approved', 're_queried', 'resolved_by_approver', 'undone')),
  resolution_note TEXT, resolved_by UUID, resolved_at TIMESTAMPTZ, UNIQUE (organization_id, profile_id, work_date, round));
CREATE TABLE approval_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(), organization_id UUID NOT NULL, request_type TEXT NOT NULL,
  request_key TEXT NOT NULL, employee_id UUID, employee_name TEXT, employee_designation TEXT,
  action TEXT NOT NULL, from_status TEXT, to_status TEXT NOT NULL, actor_id UUID, actor_name TEXT,
  actor_designation TEXT, reason TEXT, detail JSONB NOT NULL DEFAULT '{}'::jsonb,
  occurred_at TIMESTAMPTZ NOT NULL DEFAULT now(), tx_id BIGINT NOT NULL DEFAULT txid_current(),
  CONSTRAINT approval_events_action_check CHECK (action IN ('submitted', 'self_certified', 'approved', 'rejected', 'reopened',
    'cancelled', 'paid', 'responded', 'resolved', 'included_in_payroll')));   -- as 064 left it
CREATE UNIQUE INDEX ux_approval_events_once ON approval_events (organization_id, request_type, request_key, to_status, tx_id);
CREATE TABLE notif_log (type text, to_ids uuid[], data jsonb);

CREATE FUNCTION auth_profile_id() RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$ SELECT id FROM profiles WHERE auth_user_id = auth.uid() $$;
CREATE FUNCTION auth_org_id() RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$ SELECT organization_id FROM profiles WHERE auth_user_id = auth.uid() $$;
CREATE FUNCTION auth_is_partner() RETURNS bool LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$ SELECT COALESCE((SELECT role = 'partner' FROM profiles WHERE auth_user_id = auth.uid()), false) $$;
-- 056 rule simplified: a partner decides any non-partner; the person someone reports to decides them
CREATE FUNCTION approval_can_decide(p_owner uuid) RETURNS bool LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT auth_profile_id() IS NOT NULL AND p_owner IS DISTINCT FROM auth_profile_id() AND EXISTS (
    SELECT 1 FROM profiles o WHERE o.id = p_owner AND o.organization_id = auth_org_id() AND (
      (auth_is_partner() AND o.role <> 'partner') OR o.reports_to = auth_profile_id())) $$;
CREATE FUNCTION approval_can_view(p_owner uuid) RETURNS bool LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT p_owner = auth_profile_id() OR approval_can_decide(p_owner) $$;
CREATE FUNCTION timesheet_can_decide(p_owner uuid) RETURNS bool LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$ SELECT approval_can_decide(p_owner) $$;
CREATE FUNCTION approval_designation(p uuid) RETURNS text LANGUAGE sql AS $$ SELECT role FROM profiles WHERE id = p $$;
CREATE FUNCTION approval_log(p_org UUID, p_type TEXT, p_key TEXT, p_employee UUID, p_action TEXT,
  p_from TEXT, p_to TEXT, p_actor UUID, p_reason TEXT, p_detail JSONB, p_at TIMESTAMPTZ DEFAULT now())
RETURNS VOID LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  INSERT INTO approval_events (organization_id, request_type, request_key, employee_id, action, from_status, to_status, actor_id, reason, detail, occurred_at)
  VALUES (p_org, p_type, p_key, p_employee, p_action, p_from, p_to, p_actor, NULLIF(btrim(COALESCE(p_reason, '')), ''), COALESCE(p_detail, '{}'), p_at)
  ON CONFLICT (organization_id, request_type, request_key, to_status, tx_id) DO NOTHING $$;
CREATE FUNCTION notif_name(p uuid) RETURNS text LANGUAGE sql AS $$ SELECT full_name FROM profiles WHERE id = p $$;
CREATE FUNCTION notif_approvers(p_org uuid, p_subject uuid, p_min int) RETURNS uuid[] LANGUAGE sql AS $$ SELECT ARRAY[(SELECT reports_to FROM profiles WHERE id = p_subject)] $$;
CREATE FUNCTION notif_enqueue(p_org uuid, p_subject uuid, p_type text, p_rel_table text, p_rel_id uuid, p_key text,
  p_to uuid[], p_cc uuid[], p_data jsonb, p_actor uuid DEFAULT NULL, p_ttl interval DEFAULT '3 days',
  p_allow_inactive boolean DEFAULT false, p_cc_include_actor boolean DEFAULT false)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$ INSERT INTO notif_log VALUES (p_type, p_to, p_data) $$;
-- 057 helpers the rounds trigger / guard use
CREATE FUNCTION timesheet_day_query_open(p_org UUID, p_profile UUID, p_date DATE) RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (SELECT 1 FROM timesheet_day_queries q WHERE q.organization_id = p_org AND q.profile_id = p_profile AND q.work_date = p_date AND q.status IN ('open', 'responded')) $$;
CREATE FUNCTION timesheet_day_snapshot(p_org UUID, p_profile UUID, p_date DATE) RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id', t.id, 'hours', t.hours, 'narration', t.narration, 'status', t.status)), '[]')
    FROM timesheet_entries t WHERE t.organization_id = p_org AND t.profile_id = p_profile AND t.entry_date = p_date AND t.status <> 'draft' $$;

ALTER TABLE timesheet_entries ENABLE ROW LEVEL SECURITY;
GRANT SELECT, INSERT, UPDATE, DELETE ON timesheet_entries TO authenticated;
CREATE POLICY te_sel ON timesheet_entries FOR SELECT TO authenticated USING (organization_id = auth_org_id());
CREATE POLICY te_ins ON timesheet_entries FOR INSERT TO authenticated WITH CHECK (organization_id = auth_org_id() AND profile_id = auth_profile_id());
CREATE POLICY te_upd ON timesheet_entries FOR UPDATE TO authenticated
  USING (organization_id = auth_org_id() AND (profile_id = auth_profile_id() OR timesheet_can_decide(profile_id)))
  WITH CHECK (organization_id = auth_org_id() AND (profile_id = auth_profile_id() OR timesheet_can_decide(profile_id)));
CREATE POLICY te_del ON timesheet_entries FOR DELETE TO authenticated USING (profile_id = auth_profile_id() AND status = 'draft');
