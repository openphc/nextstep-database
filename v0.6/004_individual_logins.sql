-- OPHC-183: facility staff log in as individual users (decided 1 Dec 2026, Eshan to confirm).
-- Each person has their own phone and OTP, so the "one shared login per facility" model is switched off:
--   * the roles of the people Dr Garima listed on 30 Nov are made active (MPW at an AAM, MO at a PHC,
--     MSW at an SDH) and an INTERN role is added (interns work at PHCs and SDHs);
--   * the FACILITY_LOGIN role is kept (old user_role rows may still point at it) but made inactive;
--   * app_user.is_shared_login is dropped (nothing reads it: checked in 001 to 003 and the functions);
--   * the CARE_COORDINATOR description no longer says it uses a shared DH login.
-- "Who did what" now comes from the user ID. Access rules are unchanged: staff see members through
-- user_facility and the facilities' coverage, ASHAs through member_user.
--
-- Facility access needs an ACTIVE role that is not assigned_members_only (see user_scope in 002), so a
-- user who holds only FACILITY_LOGIN would lose all access when it is switched off. The check below stops
-- the migration if such a user exists: give them a real role first.

DO $$
DECLARE
  v_names text;
BEGIN
  SELECT string_agg(u.name || ' (' || u.phone || ')', ', ') INTO v_names
    FROM masterdata.app_user u
   WHERE u.is_active
     AND EXISTS (SELECT 1 FROM masterdata.user_role ur
                   JOIN masterdata.role r ON r.id = ur.role_id AND r.code = 'FACILITY_LOGIN'
                  WHERE ur.user_id = u.id)
     AND NOT EXISTS (SELECT 1 FROM masterdata.user_role ur
                       JOIN masterdata.role r ON r.id = ur.role_id
                      WHERE ur.user_id = u.id AND r.code <> 'FACILITY_LOGIN' AND r.is_active);
  IF v_names IS NOT NULL THEN
    RAISE EXCEPTION 'OPHC-183: these users hold only the FACILITY_LOGIN role and would lose access: %. Give each a real role (MO, MSW, MPW, INTERN, ANM ...) first.', v_names;
  END IF;
END $$;

UPDATE masterdata.role SET is_active = true, description = 'Multi-purpose worker at an AAM'
 WHERE code = 'MPW';
UPDATE masterdata.role SET is_active = true, description = 'Medical officer at a PHC'
 WHERE code = 'MO';
UPDATE masterdata.role SET is_active = true, description = 'Medical social worker at an SDH'
 WHERE code = 'MSW';
INSERT INTO masterdata.role (code, name, description, is_active)
VALUES ('INTERN', 'Intern', 'Medical intern at a PHC or SDH', true)
ON CONFLICT (code) DO NOTHING;

UPDATE masterdata.role
   SET is_active   = false,
       description = 'Not used: every person has their own login (OPHC-183)'
 WHERE code = 'FACILITY_LOGIN';

UPDATE masterdata.role
   SET description = 'Care coordinator at the DH, with their own login'
 WHERE code = 'CARE_COORDINATOR';

ALTER TABLE masterdata.app_user DROP COLUMN IF EXISTS is_shared_login;

-- audit.member_access.facility_id was "acting facility for shared logins". A user can now work at
-- more than one facility, so it records the facility the user acted from.
COMMENT ON COLUMN audit.member_access.facility_id IS 'facility the user acted from';
