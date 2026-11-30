-- Next Step DB design v0.5 (OPHC-173): reference data for the Indian pilot.
-- A deployment elsewhere loads its own rows here; no schema change.

INSERT INTO masterdata.location_type (code, name, level) VALUES
  ('STATE',        'State',                      1),
  ('DISTRICT',     'District',                   2),
  ('SUB_DISTRICT', 'Sub-district (taluk, block)', 3),
  ('VILLAGE',      'Village',                    4),
  ('WARD',         'Ward',                       4)
ON CONFLICT (code) DO NOTHING;

-- OPEN (meeting Q3, Q4): AAM and SC may be one place in Ballabhgarh; CHC may not be used.
INSERT INTO masterdata.facility_type (code, name, level) VALUES
  ('DH',  'District Hospital',        1),
  ('MC',  'Medical college / tertiary', 1),
  ('SDH', 'Sub-District Hospital',    2),
  ('CHC', 'Community Health Centre',  3),
  ('PHC', 'Primary Health Centre',    4),
  ('AAM', 'Ayushman Arogya Mandir',   5),
  ('SC',  'Sub Centre',               5)
ON CONFLICT (code) DO NOTHING;

-- Roles from the field list (25 Nov meeting). Only the first five are used by the app
-- now (one shared login per facility); the rest are kept, switched off, for later.
INSERT INTO masterdata.role (code, name, description, is_active) VALUES
  ('ASHA',             'ASHA',                      NULL, true),
  ('ANM',              'ANM',                       NULL, true),
  ('FACILITY_LOGIN',   'Shared facility login',     'One login per PHC, SDH, DH or medical college', true),
  ('CARE_COORDINATOR', 'Care coordinator (DH)',     'Uses the DH shared login', true),
  ('ADMIN',            'Administrator',             NULL, true),
  ('MPW',              'Multi-purpose worker',      'Not used by the app yet', false),
  ('MO',               'Medical officer',           'Not used by the app yet', false),
  ('NURSE',            'Nurse',                     'Not used by the app yet', false),
  ('LAB_TECH',         'Lab technician',            'Not used by the app yet', false),
  ('PHARMACIST',       'Pharmacist',                'Not used by the app yet', false),
  ('DEO',              'Data entry operator',       'Not used by the app yet', false),
  ('SPECIALIST',       'Specialist',                'Not used by the app yet', false),
  ('SR',               'Senior resident',           'Not used by the app yet', false),
  ('JR',               'Junior resident',           'Not used by the app yet', false),
  ('MSW',              'Medical social worker',     'Not used by the app yet', false)
ON CONFLICT (code) DO NOTHING;

INSERT INTO member.identifier_type (code, name, value_regex) VALUES
  ('ABHA',         'ABHA number',                    '^[0-9]{14}$'),
  ('ABHA_ADDRESS', 'ABHA address',                   '^[A-Za-z0-9._]+@[a-z]+$'),
  ('RCH',          'RCH ID',                         NULL),   -- format to confirm from the export
  ('NCD',          'NCD portal ID',                  NULL),
  ('MPI',          'MPI ID (shared patient index)',  NULL)
ON CONFLICT (code) DO NOTHING;

-- The pilot has two programmes: HRP (high-risk pregnancy) and NCD. Programme-specific fields for
-- NCD live in member_programme.details until they settle; LMP and EDD apply to HRP.
INSERT INTO member.programme (code, name) VALUES
  ('HRP', 'High-risk pregnancy'),
  ('NCD', 'Non-communicable diseases')
ON CONFLICT (code) DO NOTHING;

-- The ASHA sees only the members mapped to her (member_user). Every other role sees
-- what its facility covers.
UPDATE masterdata.role SET assigned_members_only = true WHERE code = 'ASHA';

-- Staff at any facility except the ASHA may search for a member anywhere in the district:
-- the district is the search boundary. A facility's district is the ancestor of this level
-- above the places it covers.
UPDATE masterdata.location_type SET is_search_boundary = true WHERE code = 'DISTRICT';
