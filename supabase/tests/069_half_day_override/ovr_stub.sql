CREATE ROLE authenticated NOLOGIN; CREATE ROLE anon NOLOGIN;
CREATE SCHEMA auth;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('test.uid', true), '')::uuid $$;
GRANT USAGE ON SCHEMA auth, public TO authenticated;
CREATE TABLE organizations (id uuid PRIMARY KEY);
CREATE TABLE profiles (id uuid PRIMARY KEY, organization_id uuid, auth_user_id uuid, role text, is_active bool DEFAULT true,
  joining_date date, exit_date date, deleted_at timestamptz, full_name text, UNIQUE (organization_id, id));
CREATE TABLE leaves (organization_id uuid, profile_id uuid, leave_date date, status text);
CREATE TABLE holidays (organization_id uuid, holiday_date date);
CREATE FUNCTION auth_profile_id() RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER AS $$ SELECT id FROM public.profiles WHERE auth_user_id = auth.uid() $$;
CREATE FUNCTION auth_org_id() RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER AS $$ SELECT organization_id FROM public.profiles WHERE auth_user_id = auth.uid() $$;
CREATE FUNCTION auth_rank() RETURNS int LANGUAGE sql STABLE SECURITY DEFINER AS $$ SELECT CASE (SELECT role FROM public.profiles WHERE auth_user_id = auth.uid()) WHEN 'partner' THEN 90 WHEN 'manager' THEN 70 ELSE 10 END $$;
CREATE FUNCTION auth_profile_visible(p uuid) RETURNS bool LANGUAGE sql AS $$ SELECT true $$;
CREATE FUNCTION org_today(p uuid) RETURNS date LANGUAGE sql AS $$ SELECT DATE '2026-11-30' $$;
CREATE FUNCTION attendance_day_type(p_org uuid, p_date date) RETURNS text LANGUAGE sql AS $$
  SELECT CASE WHEN EXTRACT(ISODOW FROM p_date) = 7 THEN 'weekly_off' WHEN EXTRACT(ISODOW FROM p_date) = 6 THEN 'optional_saturday'
    WHEN EXISTS (SELECT 1 FROM holidays h WHERE h.holiday_date = p_date) THEN 'holiday' ELSE 'working' END $$;
CREATE FUNCTION attendance_base_status(p_org uuid, p_profile uuid, p_date date) RETURNS text LANGUAGE sql AS $$ SELECT 'absent' $$;
CREATE TABLE el_sync_log (d date);
CREATE FUNCTION sync_override_el_credit(p_org uuid, p_profile uuid, p_date date) RETURNS void LANGUAGE sql AS $$ INSERT INTO el_sync_log VALUES (p_date) $$;
