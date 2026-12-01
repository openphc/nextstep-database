-- Checks for 004_individual_logins.sql. Run on a database with 001 to 004 applied:
--   psql -d <db> -v ON_ERROR_STOP=1 -f individual_logins_test.sql
CREATE OR REPLACE FUNCTION pg_temp.check(p_name text, p_ok boolean) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'FAIL: %', p_name; END IF;
  RAISE NOTICE 'PASS: %', p_name;
END $$;

SELECT pg_temp.check('is_shared_login column is gone', NOT EXISTS (
  SELECT 1 FROM information_schema.columns
   WHERE table_schema = 'masterdata' AND table_name = 'app_user' AND column_name = 'is_shared_login'));
SELECT pg_temp.check('FACILITY_LOGIN is inactive',
  (SELECT NOT is_active FROM masterdata.role WHERE code = 'FACILITY_LOGIN'));
SELECT pg_temp.check('MPW, MO, MSW and INTERN are active',
  (SELECT count(*) FROM masterdata.role WHERE code IN ('MPW', 'MO', 'MSW', 'INTERN') AND is_active) = 4);
SELECT pg_temp.check('the ASHA is still assigned-members-only and active',
  (SELECT is_active AND assigned_members_only FROM masterdata.role WHERE code = 'ASHA'));
SELECT pg_temp.check('CARE_COORDINATOR no longer mentions a shared login',
  (SELECT description NOT ILIKE '%shared%' FROM masterdata.role WHERE code = 'CARE_COORDINATOR'));

-- Facility access with the new roles is covered by v0.5/test/visibility_test.sql, which gives the facility
-- users MO and MSW roles and passes before and after 004. The guard in 004 (a user holding only
-- FACILITY_LOGIN stops the migration) was tested by hand: see the pull request.
