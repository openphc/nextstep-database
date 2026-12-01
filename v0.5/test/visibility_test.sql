-- Visibility and constraint tests for DB design v0.5. Run after 001-003 on an empty
-- database:  psql -v ON_ERROR_STOP=1 -f test/visibility_test.sql
-- Synthetic data only; names and places are made up. Each check prints PASS or FAIL.
\set QUIET on
SET client_min_messages = notice;

-- Fixed IDs make the expected results readable.
CREATE TEMP TABLE ids (k text PRIMARY KEY, id uuid DEFAULT gen_random_uuid());
INSERT INTO ids (k) VALUES
 ('state'),('d1'),('d2'),('block'),('block2'),('v1'),('v2'),('v3'),('v4'),('v5'),('v6'),('v7'),
 ('dh'),('sdh'),('phc_k'),('phc_b'),('phc_p'),('sc1'),('sc4'),
 ('u_asha_a'),('u_asha_b'),('u_anm1'),('u_phc_k'),('u_phc_b'),('u_sdh'),('u_dh'),('u_phc_p'),
 ('p_v1'),('p_v2'),('p_v3a'),('p_v3b'),('p_v5'),('p_v6'),('p_v7'),('p_nonres_phcb'),('p_nonres_dh');
CREATE FUNCTION pg_temp.i(text) RETURNS uuid LANGUAGE sql AS $$ SELECT id FROM ids WHERE k = $1 $$;
CREATE FUNCTION pg_temp.lt(text) RETURNS uuid LANGUAGE sql AS $$ SELECT id FROM masterdata.location_type WHERE code = $1 $$;
CREATE FUNCTION pg_temp.ft(text) RETURNS uuid LANGUAGE sql AS $$ SELECT id FROM masterdata.facility_type WHERE code = $1 $$;
CREATE FUNCTION pg_temp.rl(text) RETURNS uuid LANGUAGE sql AS $$ SELECT id FROM masterdata.role WHERE code = $1 $$;

-- Geography: Haryana > Faridabad (d1) > Ballabhgarh > villages, and a second district, Palwal
-- (d2), to test the search boundary. Village Three has two ASHAs.
INSERT INTO masterdata.location (id, location_type_id, parent_id, name) VALUES
 (pg_temp.i('state'),  pg_temp.lt('STATE'),        NULL,                 'Haryana'),
 (pg_temp.i('d1'),     pg_temp.lt('DISTRICT'),     pg_temp.i('state'),   'Faridabad'),
 (pg_temp.i('d2'),     pg_temp.lt('DISTRICT'),     pg_temp.i('state'),   'Palwal'),
 (pg_temp.i('block'),  pg_temp.lt('SUB_DISTRICT'), pg_temp.i('d1'),      'Ballabhgarh'),
 (pg_temp.i('block2'), pg_temp.lt('SUB_DISTRICT'), pg_temp.i('d2'),      'Palwal block'),
 (pg_temp.i('v1'), pg_temp.lt('VILLAGE'), pg_temp.i('block'),  'Village One'),
 (pg_temp.i('v2'), pg_temp.lt('VILLAGE'), pg_temp.i('block'),  'Village Two'),
 (pg_temp.i('v3'), pg_temp.lt('VILLAGE'), pg_temp.i('block'),  'Village Three'),
 (pg_temp.i('v4'), pg_temp.lt('VILLAGE'), pg_temp.i('block'),  'Village Four'),
 (pg_temp.i('v5'), pg_temp.lt('VILLAGE'), pg_temp.i('block'),  'Village Five'),
 (pg_temp.i('v6'), pg_temp.lt('WARD'),    pg_temp.i('block'),  'Ward Six'),
 (pg_temp.i('v7'), pg_temp.lt('VILLAGE'), pg_temp.i('block2'), 'Village Seven');

-- Facilities have no location column: what they cover is in location_facility.
INSERT INTO masterdata.facility (id, facility_type_id, parent_facility_id, name) VALUES
 (pg_temp.i('dh'),    pg_temp.ft('DH'),  NULL,                'DH Faridabad'),
 (pg_temp.i('sdh'),   pg_temp.ft('SDH'), pg_temp.i('dh'),     'SDH Ballabhgarh'),
 (pg_temp.i('phc_k'), pg_temp.ft('PHC'), pg_temp.i('sdh'),    'PHC Kheri'),
 (pg_temp.i('phc_b'), pg_temp.ft('PHC'), pg_temp.i('sdh'),    'PHC Bhanakpur'),
 (pg_temp.i('sc1'),   pg_temp.ft('AAM'), pg_temp.i('phc_k'),  'AAM One'),
 (pg_temp.i('sc4'),   pg_temp.ft('AAM'), pg_temp.i('phc_b'),  'AAM Four'),
 (pg_temp.i('phc_p'), pg_temp.ft('PHC'), NULL,                'PHC Palwal');

INSERT INTO masterdata.location_facility (location_id, facility_id) VALUES
 (pg_temp.i('v1'), pg_temp.i('phc_k')), (pg_temp.i('v2'), pg_temp.i('phc_k')), (pg_temp.i('v3'), pg_temp.i('phc_k')),
 (pg_temp.i('v4'), pg_temp.i('phc_b')), (pg_temp.i('v5'), pg_temp.i('phc_b')),
 (pg_temp.i('v6'), pg_temp.i('sdh')),
 (pg_temp.i('v1'), pg_temp.i('sc1')), (pg_temp.i('v2'), pg_temp.i('sc1')), (pg_temp.i('v3'), pg_temp.i('sc1')),
 (pg_temp.i('v4'), pg_temp.i('sc4')), (pg_temp.i('v5'), pg_temp.i('sc4')),
 (pg_temp.i('d1'), pg_temp.i('dh')),            -- the DH covers its whole district
 (pg_temp.i('v7'), pg_temp.i('phc_p'));

INSERT INTO masterdata.app_user (id, name, phone) VALUES
 (pg_temp.i('u_asha_a'), 'Asha A',               '+919800000001'),
 (pg_temp.i('u_asha_b'), 'Asha B',               '+919800000002'),
 (pg_temp.i('u_anm1'),   'ANM AAM One',          '+919800000003'),
 (pg_temp.i('u_phc_k'),  'PHC Kheri login',      '+919800000004'),
 (pg_temp.i('u_phc_b'),  'PHC Bhanakpur login',  '+919800000005'),
 (pg_temp.i('u_sdh'),    'SDH login',            '+919800000006'),
 (pg_temp.i('u_dh'),     'DH care coordinator',  '+919800000007'),
 (pg_temp.i('u_phc_p'),  'PHC Palwal login',     '+919800000008');

-- Individual logins (OPHC-183): PHC staff hold MO and SDH staff hold MSW. These roles are inactive in v0.5
-- reference data and active after 004, so the test switches them on (the same either way).
UPDATE masterdata.role SET is_active = true WHERE code IN ('MO', 'MSW');

INSERT INTO masterdata.user_role (user_id, role_id) VALUES
 (pg_temp.i('u_asha_a'), pg_temp.rl('ASHA')), (pg_temp.i('u_asha_b'), pg_temp.rl('ASHA')),
 (pg_temp.i('u_anm1'), pg_temp.rl('ANM')),
 (pg_temp.i('u_phc_k'), pg_temp.rl('MO')), (pg_temp.i('u_phc_b'), pg_temp.rl('MO')),
 (pg_temp.i('u_sdh'), pg_temp.rl('MSW')), (pg_temp.i('u_dh'), pg_temp.rl('CARE_COORDINATOR')),
 (pg_temp.i('u_phc_p'), pg_temp.rl('MO'));

INSERT INTO masterdata.user_facility (user_id, facility_id) VALUES
 (pg_temp.i('u_asha_a'), pg_temp.i('sc1')), (pg_temp.i('u_asha_b'), pg_temp.i('sc1')), (pg_temp.i('u_anm1'), pg_temp.i('sc1')),
 (pg_temp.i('u_phc_k'), pg_temp.i('phc_k')), (pg_temp.i('u_phc_b'), pg_temp.i('phc_b')),
 (pg_temp.i('u_sdh'), pg_temp.i('sdh')), (pg_temp.i('u_dh'), pg_temp.i('dh')),
 (pg_temp.i('u_phc_p'), pg_temp.i('phc_p'));

INSERT INTO member.member (id, name, sex, age_years, age_recorded_on, mobile, is_resident,
                           location_id, registered_facility_id, source) VALUES
 (pg_temp.i('p_v1'),  'Sunita Devi',  'F', 24, current_date, '+919811111111', true,  pg_temp.i('v1'), pg_temp.i('sc1'),   'synthetic'),
 (pg_temp.i('p_v2'),  'Rekha',        'F', 29, current_date, '+919811111112', true,  pg_temp.i('v2'), pg_temp.i('sc1'),   'synthetic'),
 (pg_temp.i('p_v3a'), 'Pooja Kumari', 'F', 21, current_date, '+919811111113', true,  pg_temp.i('v3'), pg_temp.i('sc1'),   'synthetic'),
 (pg_temp.i('p_v3b'), 'Puja Kumari',  'F', 33, current_date, '+919811111113', true,  pg_temp.i('v3'), pg_temp.i('phc_k'), 'synthetic'),
 (pg_temp.i('p_v5'),  'Meena',        'F', 27, current_date, '+919811111115', true,  pg_temp.i('v5'), pg_temp.i('sc4'),   'synthetic'),
 (pg_temp.i('p_v6'),  'Anita',        'F', 30, current_date, '+919811111116', true,  pg_temp.i('v6'), pg_temp.i('sdh'),   'synthetic'),
 (pg_temp.i('p_v7'),  'Rani Verma',   'F', 28, current_date, '+919811111119', true,  pg_temp.i('v7'), pg_temp.i('phc_p'), 'synthetic'),
 (pg_temp.i('p_nonres_phcb'), 'Kavita (from Palwal)', 'F', 26, current_date, '+919811111117', false, NULL, pg_temp.i('phc_b'), 'synthetic'),
 (pg_temp.i('p_nonres_dh'),   'Savita (from Delhi)',  'F', 31, current_date, '+919811111118', false, NULL, pg_temp.i('dh'),    'synthetic');

-- Village Three has two ASHAs: Asha A looks after Pooja, Asha B after Puja.
INSERT INTO member.member_user (member_id, user_id, source) VALUES
 (pg_temp.i('p_v1'),  pg_temp.i('u_asha_a'), 'manual'),
 (pg_temp.i('p_v2'),  pg_temp.i('u_asha_a'), 'manual'),
 (pg_temp.i('p_v3a'), pg_temp.i('u_asha_a'), 'manual'),
 (pg_temp.i('p_v3b'), pg_temp.i('u_asha_b'), 'manual');

-- ---------------------------------------------------------------------
-- Check 1: the default view, through RLS as the app role.
-- ---------------------------------------------------------------------
CREATE TEMP TABLE expected (user_k text, member_k text);
INSERT INTO expected VALUES
 -- each ASHA sees only the members mapped to her, even in a village she shares with another ASHA
 ('u_asha_a','p_v1'),('u_asha_a','p_v2'),('u_asha_a','p_v3a'),
 ('u_asha_b','p_v3b'),
 -- the ANM sees every member of AAM One's villages (V1, V2, V3)
 ('u_anm1','p_v1'),('u_anm1','p_v2'),('u_anm1','p_v3a'),('u_anm1','p_v3b'),
 -- each PHC sees its own villages and its own registrations; the SDH its ward
 ('u_phc_k','p_v1'),('u_phc_k','p_v2'),('u_phc_k','p_v3a'),('u_phc_k','p_v3b'),
 ('u_phc_b','p_v5'),('u_phc_b','p_nonres_phcb'),
 ('u_sdh','p_v6'),
 -- the DH covers the whole district of Faridabad, plus what it registered itself
 ('u_dh','p_v1'),('u_dh','p_v2'),('u_dh','p_v3a'),('u_dh','p_v3b'),('u_dh','p_v5'),('u_dh','p_v6'),('u_dh','p_nonres_dh'),
 -- Palwal is another district
 ('u_phc_p','p_v7');
GRANT SELECT ON expected, ids TO nextstep_app;

CREATE TEMP TABLE actual (user_k text, member_k text);
GRANT INSERT ON actual TO nextstep_app;

DO $$
DECLARE r record; s record;
BEGIN
  FOR r IN SELECT k, id FROM ids WHERE k LIKE 'u\_%' LOOP
    SELECT * INTO s FROM masterdata.user_scope(r.id);
    PERFORM masterdata.apply_scope(s.location_ids, s.facility_ids, r.id, s.search_location_ids, s.search_facility_ids);
    SET LOCAL ROLE nextstep_app;
    INSERT INTO actual SELECT r.k, ids.k FROM member.member m JOIN ids ON ids.id = m.id;
    RESET ROLE;
  END LOOP;
END $$;

\echo '--- Check 1: default view (rows below are mismatches; none expected) ---'
(SELECT 'missing' AS problem, * FROM expected EXCEPT SELECT 'missing', * FROM actual)
UNION ALL
(SELECT 'extra', * FROM actual EXCEPT SELECT 'extra', * FROM expected)
ORDER BY 1, 2, 3;
SELECT format('default view: %s expected, %s actual, %s',
              (SELECT count(*) FROM expected), (SELECT count(*) FROM actual),
              CASE WHEN NOT EXISTS (SELECT * FROM expected EXCEPT SELECT * FROM actual)
                    AND NOT EXISTS (SELECT * FROM actual EXCEPT SELECT * FROM expected)
                   THEN 'PASS' ELSE 'FAIL' END) AS result;

-- ---------------------------------------------------------------------
-- Check 2: an ASHA cannot insert a member directly; she registers through register_member().
-- ---------------------------------------------------------------------
DO $$
DECLARE s record; ok boolean := false; v5 uuid; sc4 uuid; asha uuid;
BEGIN
  SELECT id INTO v5 FROM ids WHERE k = 'v5';
  SELECT id INTO sc4 FROM ids WHERE k = 'sc4';
  SELECT id INTO asha FROM ids WHERE k = 'u_asha_a';
  SELECT * INTO s FROM masterdata.user_scope(asha);
  PERFORM masterdata.apply_scope(s.location_ids, s.facility_ids, asha, s.search_location_ids, s.search_facility_ids);
  SET LOCAL ROLE nextstep_app;
  BEGIN
    INSERT INTO member.member (name, sex, age_years, age_recorded_on, mobile, is_resident,
                               location_id, registered_facility_id, registered_by, source)
    VALUES ('Direct insert', 'F', 25, current_date, '+919822222222', true, v5, sc4, asha, 'walk_in');
  EXCEPTION WHEN insufficient_privilege THEN ok := true;
  END;
  RESET ROLE;
  RAISE NOTICE 'ASHA cannot insert a member directly: %', CASE WHEN ok THEN 'PASS' ELSE 'FAIL' END;
END $$;

-- Check 3: no scope set means no rows.
SET ROLE nextstep_app;
SELECT format('no scope, no rows: %s', CASE WHEN count(*) = 0 THEN 'PASS' ELSE 'FAIL' END) AS result FROM member.member;
RESET ROLE;

-- ---------------------------------------------------------------------
-- Check 4: two ASHAs in one village. Each worklist is the member_user rows.
-- ---------------------------------------------------------------------
SELECT format('Asha A worklist %s (3 expected), Asha B worklist %s (1 expected), both in Village Three: %s',
  (SELECT count(*) FROM member.member_user WHERE user_id = pg_temp.i('u_asha_a') AND valid_to IS NULL),
  (SELECT count(*) FROM member.member_user WHERE user_id = pg_temp.i('u_asha_b') AND valid_to IS NULL),
  CASE WHEN (SELECT count(DISTINCT mu.user_id) FROM member.member_user mu JOIN member.member m ON m.id = mu.member_id
              WHERE m.location_id = pg_temp.i('v3') AND mu.valid_to IS NULL) = 2
        AND (SELECT count(*) FROM member.member_user WHERE user_id = pg_temp.i('u_asha_a') AND valid_to IS NULL) = 3
        AND (SELECT count(*) FROM member.member_user WHERE user_id = pg_temp.i('u_asha_b') AND valid_to IS NULL) = 1
       THEN 'PASS' ELSE 'FAIL' END) AS result;

-- Check 5: one ASHA per member at a time.
DO $$
BEGIN
  INSERT INTO member.member_user (member_id, user_id)
  VALUES ((SELECT id FROM ids WHERE k='p_v1'), (SELECT id FROM ids WHERE k='u_asha_b'));
  RAISE NOTICE 'second open ASHA for one member blocked: FAIL';
EXCEPTION WHEN exclusion_violation THEN RAISE NOTICE 'second open ASHA for one member blocked: PASS';
END $$;

-- Check 6: reassigning keeps history (close one row, open another).
UPDATE member.member_user SET valid_to = current_date + 1
 WHERE member_id = pg_temp.i('p_v3b') AND valid_to IS NULL;
INSERT INTO member.member_user (member_id, user_id, valid_from)
VALUES (pg_temp.i('p_v3b'), pg_temp.i('u_asha_a'), current_date + 1);
SELECT format('reassigning keeps history: %s',
       CASE WHEN (SELECT count(*) FROM member.member_user WHERE member_id = pg_temp.i('p_v3b')) = 2 THEN 'PASS' ELSE 'FAIL' END) AS result;

-- Check 7: the same ABHA cannot belong to two members.
INSERT INTO member.member_identifier (member_id, identifier_type_id, value)
VALUES (pg_temp.i('p_v1'), (SELECT id FROM member.identifier_type WHERE code='ABHA'), '12345678901234');
DO $$
BEGIN
  INSERT INTO member.member_identifier (member_id, identifier_type_id, value)
  VALUES ((SELECT id FROM ids WHERE k='p_v2'), (SELECT id FROM member.identifier_type WHERE code='ABHA'), '12345678901234');
  RAISE NOTICE 'duplicate ABHA blocked: FAIL';
EXCEPTION WHEN unique_violation THEN RAISE NOTICE 'duplicate ABHA blocked: PASS';
END $$;

-- ---------------------------------------------------------------------
-- Checks 8 to 11: the location tree.
-- ---------------------------------------------------------------------
-- 8. Moving a branch re-paths everything under it.
INSERT INTO masterdata.location (id, location_type_id, parent_id, name)
VALUES (gen_random_uuid(), pg_temp.lt('DISTRICT'), pg_temp.i('state'), 'Gurugram');
UPDATE masterdata.location SET parent_id = (SELECT id FROM masterdata.location WHERE name = 'Gurugram') WHERE id = pg_temp.i('block');
SELECT format('moving a block re-paths its villages: %s',
       CASE WHEN (SELECT path FROM masterdata.location WHERE id = pg_temp.i('v1'))
                 = (SELECT path FROM masterdata.location WHERE name = 'Gurugram')
                   || text2ltree(replace(pg_temp.i('block')::text,'-','')) || text2ltree(replace(pg_temp.i('v1')::text,'-',''))
            THEN 'PASS' ELSE 'FAIL' END) AS result;
UPDATE masterdata.location SET parent_id = pg_temp.i('d1') WHERE id = pg_temp.i('block');

-- 9. A child must be a deeper level than its parent.
DO $$
BEGIN
  INSERT INTO masterdata.location (location_type_id, parent_id, name)
  VALUES ((SELECT id FROM masterdata.location_type WHERE code='DISTRICT'), (SELECT id FROM ids WHERE k='v1'), 'Bad district');
  RAISE NOTICE 'district under a village blocked: FAIL';
EXCEPTION WHEN raise_exception THEN RAISE NOTICE 'district under a village blocked: PASS';
END $$;

-- 10. A top-level location must be at level 1.
DO $$
BEGIN
  INSERT INTO masterdata.location (location_type_id, parent_id, name)
  VALUES ((SELECT id FROM masterdata.location_type WHERE code='VILLAGE'), NULL, 'Orphan village');
  RAISE NOTICE 'village with no parent blocked: FAIL';
EXCEPTION WHEN raise_exception THEN RAISE NOTICE 'village with no parent blocked: PASS';
END $$;

-- 11. Another country's levels need only rows, no code change (here the boundary is the chiefdom).
INSERT INTO masterdata.location_type (code, name, level, is_search_boundary)
VALUES ('REGION','Region',1,false), ('CHIEFDOM','Chiefdom',2,true), ('SECTION','Section',3,false);
WITH r AS (INSERT INTO masterdata.location (location_type_id, parent_id, name) VALUES (pg_temp.lt('REGION'), NULL, 'Northern Region') RETURNING id),
     c AS (INSERT INTO masterdata.location (location_type_id, parent_id, name) SELECT pg_temp.lt('CHIEFDOM'), id, 'Chiefdom A' FROM r RETURNING id)
INSERT INTO masterdata.location (location_type_id, parent_id, name) SELECT pg_temp.lt('SECTION'), id, 'Section 1' FROM c;
SELECT format('another country''s three-level tree: %s',
       CASE WHEN (SELECT nlevel(path) FROM masterdata.location WHERE name = 'Section 1') = 3 THEN 'PASS' ELSE 'FAIL' END) AS result;

-- ---------------------------------------------------------------------
-- Check 12: consent view returns the latest action per purpose.
-- ---------------------------------------------------------------------
INSERT INTO member.consent_event (member_id, purpose, action, channel, wording_version, recorded_at) VALUES
 (pg_temp.i('p_v1'), 'reminders', 'given',     'in_app_verbal', 'v0', now() - interval '2 days'),
 (pg_temp.i('p_v1'), 'reminders', 'withdrawn', 'in_app_verbal', 'v0', now());
SELECT format('consent withdrawal wins: %s',
       CASE WHEN NOT granted THEN 'PASS' ELSE 'FAIL' END) AS result
  FROM member.current_consent WHERE member_id = pg_temp.i('p_v1') AND purpose = 'reminders';

-- ---------------------------------------------------------------------
-- Checks 13 to 20: search and open, district-wide for facility users, narrow for an ASHA.
-- ---------------------------------------------------------------------
DO $$
DECLARE
  s record; u uuid;
  n_pk_name int; n_pk_phone int; n_pk_other_phc int; n_pk_nonres int; n_pk_dh_nonres int; n_pk_other_district int;
  n_pp_own int; n_pp_other int; n_asha_own int; n_asha_other int;
  o_other_phc int; o_other_district int; o_asha_other int; o_asha_own int; direct_other int;
  n_search_audit int; n_read_audit int;
BEGIN
  -- PHC Kheri login
  u := pg_temp.i('u_phc_k');
  SELECT * INTO s FROM masterdata.user_scope(u);
  PERFORM masterdata.apply_scope(s.location_ids, s.facility_ids, u, s.search_location_ids, s.search_facility_ids);
  SET LOCAL ROLE nextstep_app;
  SELECT count(*) INTO n_pk_name         FROM member.search_members('puja kumari');   -- Pooja and Puja
  SELECT count(*) INTO n_pk_phone        FROM member.search_members('98111111');      -- everyone in Faridabad district
  SELECT count(*) INTO n_pk_other_phc    FROM member.search_members('meena');         -- lives in PHC Bhanakpur's village
  SELECT count(*) INTO n_pk_nonres       FROM member.search_members('kavita');        -- non-resident registered at PHC Bhanakpur
  SELECT count(*) INTO n_pk_dh_nonres    FROM member.search_members('savita');        -- non-resident registered at the DH
  SELECT count(*) INTO n_pk_other_district FROM member.search_members('rani verma');  -- Palwal district
  SELECT count(*) INTO direct_other      FROM member.member WHERE id = pg_temp.i('p_v5');  -- direct read stays narrow
  SELECT count(*) INTO o_other_phc       FROM member.open_member(pg_temp.i('p_v5'), 'name');
  SELECT count(*) INTO o_other_district  FROM member.open_member(pg_temp.i('p_v7'), 'name');
  RESET ROLE;
  -- PHC Palwal login
  u := pg_temp.i('u_phc_p');
  SELECT * INTO s FROM masterdata.user_scope(u);
  PERFORM masterdata.apply_scope(s.location_ids, s.facility_ids, u, s.search_location_ids, s.search_facility_ids);
  SET LOCAL ROLE nextstep_app;
  SELECT count(*) INTO n_pp_own   FROM member.search_members('rani verma');
  SELECT count(*) INTO n_pp_other FROM member.search_members('meena');
  RESET ROLE;
  -- Asha A
  u := pg_temp.i('u_asha_a');
  SELECT * INTO s FROM masterdata.user_scope(u);
  PERFORM masterdata.apply_scope(s.location_ids, s.facility_ids, u, s.search_location_ids, s.search_facility_ids);
  SET LOCAL ROLE nextstep_app;
  SELECT count(*) INTO n_asha_own   FROM member.search_members('puja kumari');   -- Pooja is hers; Puja is Asha B's
  SELECT count(*) INTO n_asha_other FROM member.search_members('meena');         -- not hers, same district
  SELECT count(*) INTO o_asha_other FROM member.open_member(pg_temp.i('p_v5'), 'name');
  SELECT count(*) INTO o_asha_own   FROM member.open_member(pg_temp.i('p_v1'), 'id');
  RESET ROLE;
  SELECT count(*) INTO n_search_audit FROM audit.member_access WHERE action = 'search';
  SELECT count(*) INTO n_read_audit   FROM audit.member_access WHERE action = 'read';

  RAISE NOTICE 'facility search finds Pooja and Puja: % (% rows)', CASE WHEN n_pk_name = 2 THEN 'PASS' ELSE 'FAIL' END, n_pk_name;
  RAISE NOTICE 'phone search covers the whole district, not other districts: % (% rows, 8 expected)', CASE WHEN n_pk_phone = 8 THEN 'PASS' ELSE 'FAIL' END, n_pk_phone;
  RAISE NOTICE 'facility search finds a member who lives under another PHC: %', CASE WHEN n_pk_other_phc = 1 THEN 'PASS' ELSE 'FAIL' END;
  RAISE NOTICE 'facility search finds a non-resident registered at another facility in the district: % and at the DH: %',
    CASE WHEN n_pk_nonres = 1 THEN 'PASS' ELSE 'FAIL' END, CASE WHEN n_pk_dh_nonres = 1 THEN 'PASS' ELSE 'FAIL' END;
  RAISE NOTICE 'facility search does not reach another district: %', CASE WHEN n_pk_other_district = 0 THEN 'PASS' ELSE 'FAIL' END;
  RAISE NOTICE 'the other district searches its own and not Faridabad: % and %',
    CASE WHEN n_pp_own = 1 THEN 'PASS' ELSE 'FAIL' END, CASE WHEN n_pp_other = 0 THEN 'PASS' ELSE 'FAIL' END;
  RAISE NOTICE 'an ASHA''s search finds only her own member (Pooja, not Puja): % (% rows), and nobody else in the district: %',
    CASE WHEN n_asha_own = 1 THEN 'PASS' ELSE 'FAIL' END, n_asha_own, CASE WHEN n_asha_other = 0 THEN 'PASS' ELSE 'FAIL' END;
  RAISE NOTICE 'direct table read stays narrow (found members are opened through open_member): %', CASE WHEN direct_other = 0 THEN 'PASS' ELSE 'FAIL' END;
  RAISE NOTICE 'open_member: a facility user opens a member from another PHC %, not from another district %; an ASHA opens her own member % and not another %',
    CASE WHEN o_other_phc = 1 THEN 'PASS' ELSE 'FAIL' END, CASE WHEN o_other_district = 0 THEN 'PASS' ELSE 'FAIL' END,
    CASE WHEN o_asha_own = 1 THEN 'PASS' ELSE 'FAIL' END, CASE WHEN o_asha_other = 0 THEN 'PASS' ELSE 'FAIL' END;
  RAISE NOTICE 'searches audited (% rows, 10 expected) and opens audited (% rows, 2 expected): %',
    n_search_audit, n_read_audit, CASE WHEN n_search_audit = 10 AND n_read_audit = 2 THEN 'PASS' ELSE 'FAIL' END;
END $$;

-- ---------------------------------------------------------------------
-- Checks 21 to 24: registering a member through register_member().
-- ---------------------------------------------------------------------
DO $$
DECLARE
  s record; new_id uuid; k_id uuid;
  sc1 uuid; sc4 uuid; phc_k uuid; v1 uuid; v5 uuid; v7 uuid;
  asha_a uuid; asha_b uuid; anm uuid; phc_login uuid;
  seen_a int; seen_b int; seen_anm int; mapped int;
  ok_loc boolean := false; ok_fac boolean := false; ok_district boolean := false;
  seen_phc int; seen_asha int; mapped_k int;
BEGIN
  SELECT id INTO sc1 FROM ids WHERE k = 'sc1';   SELECT id INTO sc4 FROM ids WHERE k = 'sc4';
  SELECT id INTO phc_k FROM ids WHERE k = 'phc_k';
  SELECT id INTO v1 FROM ids WHERE k = 'v1';     SELECT id INTO v5 FROM ids WHERE k = 'v5';  SELECT id INTO v7 FROM ids WHERE k = 'v7';
  SELECT id INTO asha_a FROM ids WHERE k = 'u_asha_a'; SELECT id INTO asha_b FROM ids WHERE k = 'u_asha_b';
  SELECT id INTO anm FROM ids WHERE k = 'u_anm1';      SELECT id INTO phc_login FROM ids WHERE k = 'u_phc_k';

  -- 21. Asha A registers a woman in Village One at AAM One. She is mapped to Asha A.
  SELECT * INTO s FROM masterdata.user_scope(asha_a);
  PERFORM masterdata.apply_scope(s.location_ids, s.facility_ids, asha_a, s.search_location_ids, s.search_facility_ids);
  SET LOCAL ROLE nextstep_app;
  new_id := member.register_member('Geeta Devi', 'F', '+919833333333', sc1, true, v1, 28::smallint);
  SELECT count(*) INTO seen_a FROM member.member WHERE id = new_id;
  RESET ROLE;
  SELECT * INTO s FROM masterdata.user_scope(asha_b);
  PERFORM masterdata.apply_scope(s.location_ids, s.facility_ids, asha_b, s.search_location_ids, s.search_facility_ids);
  SET LOCAL ROLE nextstep_app;
  SELECT count(*) INTO seen_b FROM member.member WHERE id = new_id;
  RESET ROLE;
  SELECT * INTO s FROM masterdata.user_scope(anm);
  PERFORM masterdata.apply_scope(s.location_ids, s.facility_ids, anm, s.search_location_ids, s.search_facility_ids);
  SET LOCAL ROLE nextstep_app;
  SELECT count(*) INTO seen_anm FROM member.member WHERE id = new_id;
  RESET ROLE;
  SELECT count(*) INTO mapped FROM member.member_user WHERE member_id = new_id AND user_id = asha_a AND valid_to IS NULL;
  RAISE NOTICE 'ASHA registers a member: she is mapped to her % and sees her % ; the other ASHA does not see her % ; the ANM does %',
    CASE WHEN mapped = 1 THEN 'PASS' ELSE 'FAIL' END, CASE WHEN seen_a = 1 THEN 'PASS' ELSE 'FAIL' END,
    CASE WHEN seen_b = 0 THEN 'PASS' ELSE 'FAIL' END, CASE WHEN seen_anm = 1 THEN 'PASS' ELSE 'FAIL' END;

  -- 22. An ASHA cannot register outside her sub centre's villages, or at a facility she does not work at.
  SELECT * INTO s FROM masterdata.user_scope(asha_a);
  PERFORM masterdata.apply_scope(s.location_ids, s.facility_ids, asha_a, s.search_location_ids, s.search_facility_ids);
  SET LOCAL ROLE nextstep_app;
  BEGIN
    PERFORM member.register_member('Outside', 'F', '+919844444444', sc1, true, v5, 30::smallint);
  EXCEPTION WHEN insufficient_privilege THEN ok_loc := true;
  END;
  BEGIN
    PERFORM member.register_member('Wrong facility', 'F', '+919855555555', sc4, true, v5, 30::smallint);
  EXCEPTION WHEN insufficient_privilege THEN ok_fac := true;
  END;
  RESET ROLE;
  RAISE NOTICE 'ASHA cannot register outside her villages: %, or at another facility: %',
    CASE WHEN ok_loc THEN 'PASS' ELSE 'FAIL' END, CASE WHEN ok_fac THEN 'PASS' ELSE 'FAIL' END;

  -- 23. The PHC Kheri login registers a walk-in from Village Five (another PHC's village, same district).
  --     No ASHA mapping is made, and no ASHA sees her.
  SELECT * INTO s FROM masterdata.user_scope(phc_login);
  PERFORM masterdata.apply_scope(s.location_ids, s.facility_ids, phc_login, s.search_location_ids, s.search_facility_ids);
  SET LOCAL ROLE nextstep_app;
  k_id := member.register_member('Neha Kumari', 'F', '+919866666666', phc_k, true, v5, 26::smallint);
  SELECT count(*) INTO seen_phc FROM member.member WHERE id = k_id;
  RESET ROLE;
  SELECT count(*) INTO mapped_k FROM member.member_user WHERE member_id = k_id;
  SELECT * INTO s FROM masterdata.user_scope(asha_a);
  PERFORM masterdata.apply_scope(s.location_ids, s.facility_ids, asha_a, s.search_location_ids, s.search_facility_ids);
  SET LOCAL ROLE nextstep_app;
  SELECT count(*) INTO seen_asha FROM member.member WHERE id = k_id;
  RESET ROLE;
  RAISE NOTICE 'facility login registers a walk-in from the district: she sees her %, no ASHA mapping is made %, no ASHA sees her %',
    CASE WHEN seen_phc = 1 THEN 'PASS' ELSE 'FAIL' END, CASE WHEN mapped_k = 0 THEN 'PASS' ELSE 'FAIL' END,
    CASE WHEN seen_asha = 0 THEN 'PASS' ELSE 'FAIL' END;

  -- 24. A facility login cannot register a resident of another district.
  SELECT * INTO s FROM masterdata.user_scope(phc_login);
  PERFORM masterdata.apply_scope(s.location_ids, s.facility_ids, phc_login, s.search_location_ids, s.search_facility_ids);
  SET LOCAL ROLE nextstep_app;
  BEGIN
    PERFORM member.register_member('Other district', 'F', '+919877777777', phc_k, true, v7, 31::smallint);
  EXCEPTION WHEN insufficient_privilege THEN ok_district := true;
  END;
  RESET ROLE;
  RAISE NOTICE 'facility login cannot register a resident of another district: %', CASE WHEN ok_district THEN 'PASS' ELSE 'FAIL' END;
END $$;
