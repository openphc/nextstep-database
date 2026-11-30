-- Next Step DB design v0.5 (OPHC-173), 26 Nov 2026.
-- Plain PostgreSQL (tested on 18; needs 13+ for gen_random_uuid in core).
--
-- The 11 core tables:
--   location_type, location, facility_type, facility, role, app_user,
--   location_facility, user_facility, user_role, member, member_user
-- Nothing is country-specific: location levels, facility levels and roles are rows.
-- Plus supporting tables: member identifiers, programmes,
-- consent, login tokens and the access log.
--
-- Four schemas, one per backend module, so a module can later move to its own
-- database or be replaced by a shared registry without touching the others:
--   masterdata : locations, facilities, roles, users, mappings
--   member     : members, who looks after them, identifiers, programmes, consent
--   auth       : OTP challenges and device-bound refresh tokens
--   audit      : who searched or read which member
-- Lines marked OPEN depend on an unanswered question (see the Confluence page).

CREATE EXTENSION IF NOT EXISTS ltree;       -- location tree paths
CREATE EXTENSION IF NOT EXISTS pg_trgm;     -- fuzzy name search
CREATE EXTENSION IF NOT EXISTS btree_gist;  -- "no two open mappings at once" rules

CREATE SCHEMA IF NOT EXISTS masterdata;
CREATE SCHEMA IF NOT EXISTS member;
CREATE SCHEMA IF NOT EXISTS auth;
CREATE SCHEMA IF NOT EXISTS audit;

CREATE OR REPLACE FUNCTION masterdata.touch_updated_at() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END $$;

-- =====================================================================
-- masterdata
-- =====================================================================

-- 1. Location type: the levels of the geography, defined as data.
--    India: STATE 1, DISTRICT 2, SUB_DISTRICT 3, VILLAGE 4, WARD 4.
--    Another country: REGION 1, CHIEFDOM 2, SECTION 3, VILLAGE 4.
--    is_search_boundary marks the level that limits how far staff may search for a member
--    (the district in India). A facility's boundary is the ancestor of that level above the
--    places it covers.
CREATE TABLE masterdata.location_type (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code                text NOT NULL UNIQUE,
  name                text NOT NULL,
  level               smallint NOT NULL CHECK (level >= 1),   -- 1 = top; a child must be deeper than its parent
  is_search_boundary  boolean NOT NULL DEFAULT false,
  is_active           boolean NOT NULL DEFAULT true
);

-- 2. Location: every place, of every level, in one table. Each row points to its parent.
CREATE TABLE masterdata.location (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  location_type_id  uuid NOT NULL REFERENCES masterdata.location_type(id),
  parent_id         uuid REFERENCES masterdata.location(id),   -- empty only at the top level
  name              text NOT NULL,
  name_local        text,                                      -- local-language name
  code              text UNIQUE,                               -- government code (LGD in India)
  path              ltree NOT NULL,                            -- kept by trigger: "everything under X" is one indexed query
  external_ref      text UNIQUE,                               -- the client's or a shared registry's ID
  is_active         boolean NOT NULL DEFAULT true,
  created_at        timestamptz NOT NULL DEFAULT now(),
  updated_at        timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX location_parent_idx ON masterdata.location (parent_id);
CREATE INDEX location_type_idx ON masterdata.location (location_type_id);
CREATE INDEX location_path_gist ON masterdata.location USING gist (path);

-- path = parent's path + own id. A top-level row needs a level-1 type; a child's
-- type must be deeper than its parent's. Moving a location re-paths everything under it.
CREATE OR REPLACE FUNCTION masterdata.location_before_write() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
  own_label     ltree := text2ltree(replace(NEW.id::text, '-', ''));
  own_level     smallint;
  parent_path   ltree;
  parent_level  smallint;
BEGIN
  SELECT level INTO own_level FROM masterdata.location_type WHERE id = NEW.location_type_id;
  IF NEW.parent_id IS NULL THEN
    IF own_level <> 1 THEN
      RAISE EXCEPTION 'location "%": a top-level location needs a type at level 1 (this type is level %)', NEW.name, own_level;
    END IF;
    NEW.path := own_label;
  ELSE
    SELECT l.path, t.level INTO parent_path, parent_level
      FROM masterdata.location l JOIN masterdata.location_type t ON t.id = l.location_type_id
     WHERE l.id = NEW.parent_id;
    IF parent_path IS NULL THEN
      RAISE EXCEPTION 'location "%": parent % not found', NEW.name, NEW.parent_id;
    END IF;
    IF parent_level >= own_level THEN
      RAISE EXCEPTION 'location "%": its type (level %) must be deeper than its parent''s type (level %)',
        NEW.name, own_level, parent_level;
    END IF;
    IF parent_path ~ ('*.' || replace(NEW.id::text, '-', '') || '.*')::lquery THEN
      RAISE EXCEPTION 'location "%" cannot be moved under its own descendant', NEW.name;
    END IF;
    NEW.path := parent_path || own_label;
  END IF;
  IF TG_OP = 'UPDATE' THEN
    NEW.updated_at := now();
    IF NEW.path IS DISTINCT FROM OLD.path THEN
      UPDATE masterdata.location
         SET path = NEW.path || subpath(path, nlevel(OLD.path))
       WHERE path <@ OLD.path AND id <> NEW.id;
    END IF;
  END IF;
  RETURN NEW;
END $$;

CREATE TRIGGER location_before_write_trg
  BEFORE INSERT OR UPDATE OF parent_id, location_type_id ON masterdata.location
  FOR EACH ROW EXECUTE FUNCTION masterdata.location_before_write();

-- 3. Facility type: the levels of the health system, defined as data.
--    India: DH 1, MC 1, SDH 2, CHC 3, PHC 4, AAM 5, SC 5. The level is for ordering and
--    display only; the referral ladder itself is facility.parent_facility_id.
--    OPEN (meeting Q3, Q4): whether SC and AAM are separate in Ballabhgarh, and whether CHC is used.
CREATE TABLE masterdata.facility_type (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code        text NOT NULL UNIQUE,
  name        text NOT NULL,
  level       smallint NOT NULL CHECK (level >= 1),
  is_active   boolean NOT NULL DEFAULT true
);

-- 4. Facility: every facility, of every level. It has no location column of its own: the
--    places it serves are its location_facility rows (dated), so there is one source for it.
--    Every facility needs at least one coverage row: it is what places the facility in a district.
CREATE TABLE masterdata.facility (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  facility_type_id    uuid NOT NULL REFERENCES masterdata.facility_type(id),
  parent_facility_id  uuid REFERENCES masterdata.facility(id),     -- who it reports and refers to
  name                text NOT NULL,
  name_local          text,
  registry_code       text UNIQUE,                                 -- government facility ID (HFR in India)
  external_ref        text UNIQUE,
  is_active           boolean NOT NULL DEFAULT true,
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now(),
  CHECK (parent_facility_id IS NULL OR parent_facility_id <> id)
);
CREATE INDEX facility_parent_idx ON masterdata.facility (parent_facility_id);
CREATE INDEX facility_type_idx ON masterdata.facility (facility_type_id);
CREATE TRIGGER facility_touch_trg
  BEFORE UPDATE ON masterdata.facility
  FOR EACH ROW EXECUTE FUNCTION masterdata.touch_updated_at();

-- 5. Role. Roles the app does not use yet are loaded with is_active = false.
--    assigned_members_only = true: a user in this role sees only the members mapped to her
--    in member_user (the ASHA). false: she sees what her facility covers (ANM, PHC, SDH, DH
--    logins), the same as everyone else at that facility.
CREATE TABLE masterdata.role (
  id                     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code                   text NOT NULL UNIQUE,         -- ASHA, ANM, FACILITY_LOGIN, ...
  name                   text NOT NULL,
  description            text,
  assigned_members_only  boolean NOT NULL DEFAULT false,
  is_active              boolean NOT NULL DEFAULT true
);

-- 6. User. Named app_user because USER is a reserved word in PostgreSQL.
CREATE TABLE masterdata.app_user (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name             text NOT NULL,
  phone            text NOT NULL UNIQUE CHECK (phone ~ '^\+[1-9][0-9]{7,14}$'),  -- login ID, with country code
  is_shared_login  boolean NOT NULL DEFAULT false,    -- one login shared by a facility's staff
  is_active        boolean NOT NULL DEFAULT true,
  deactivated_at   timestamptz,
  created_at       timestamptz NOT NULL DEFAULT now(),
  updated_at       timestamptz NOT NULL DEFAULT now(),
  CHECK (is_active OR deactivated_at IS NOT NULL)
);
CREATE TRIGGER app_user_touch_trg
  BEFORE UPDATE ON masterdata.app_user
  FOR EACH ROW EXECUTE FUNCTION masterdata.touch_updated_at();

-- 7. Location-facility mapping: which locations a facility covers (its catchment).
--    Dated, because coverage changes; the same pair cannot be open twice.
CREATE TABLE masterdata.location_facility (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  location_id  uuid NOT NULL REFERENCES masterdata.location(id),
  facility_id  uuid NOT NULL REFERENCES masterdata.facility(id),
  valid_from   date NOT NULL DEFAULT current_date,
  valid_to     date,                                  -- empty = current
  CHECK (valid_to IS NULL OR valid_to > valid_from),
  EXCLUDE USING gist (location_id WITH =, facility_id WITH =, daterange(valid_from, valid_to) WITH &&)
);
CREATE INDEX location_facility_facility_idx ON masterdata.location_facility (facility_id);
CREATE INDEX location_facility_location_idx ON masterdata.location_facility (location_id);

-- 8. User-facility mapping: where a user works. For roles that see by facility, this decides what she can see.
CREATE TABLE masterdata.user_facility (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id      uuid NOT NULL REFERENCES masterdata.app_user(id),
  facility_id  uuid NOT NULL REFERENCES masterdata.facility(id),
  is_primary   boolean NOT NULL DEFAULT true,
  valid_from   date NOT NULL DEFAULT current_date,
  valid_to     date,
  CHECK (valid_to IS NULL OR valid_to > valid_from),
  EXCLUDE USING gist (user_id WITH =, facility_id WITH =, daterange(valid_from, valid_to) WITH &&)
);
CREATE INDEX user_facility_facility_idx ON masterdata.user_facility (facility_id);
CREATE INDEX user_facility_user_idx ON masterdata.user_facility (user_id);

-- 9. User-role mapping: what a user is.
CREATE TABLE masterdata.user_role (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id     uuid NOT NULL REFERENCES masterdata.app_user(id),
  role_id     uuid NOT NULL REFERENCES masterdata.role(id),
  valid_from  date NOT NULL DEFAULT current_date,
  valid_to    date,
  CHECK (valid_to IS NULL OR valid_to > valid_from),
  EXCLUDE USING gist (user_id WITH =, role_id WITH =, daterange(valid_from, valid_to) WITH &&)
);
CREATE INDEX user_role_role_idx ON masterdata.user_role (role_id);
CREATE INDEX user_role_user_idx ON masterdata.user_role (user_id);

-- =====================================================================
-- member
-- =====================================================================

-- Identifier types and programmes are rows, so a new ID or programme needs no migration.
CREATE TABLE member.identifier_type (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code         text NOT NULL UNIQUE,     -- ABHA, ABHA_ADDRESS, RCH, NCD, MPI
  name         text NOT NULL,
  value_regex  text                      -- optional format check, applied by the API
);
CREATE TABLE member.programme (
  id    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code  text NOT NULL UNIQUE,            -- HRP, NCD
  name  text NOT NULL
);

-- 10. Member: the person receiving care (the patient).
CREATE TABLE member.member (
  id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mpi_id                  uuid,                       -- ID in the shared patient index, once registered (OPHC-154)
  mpi_status              text NOT NULL DEFAULT 'pending' CHECK (mpi_status IN ('pending','linked','review')),
  name                    text NOT NULL,
  name_local              text,
  relative_name           text,                       -- husband's or father's name, shown in search results
  sex                     text NOT NULL CHECK (sex IN ('F','M','O')),   -- OPEN (meeting Q6): "Aks" = age and sex?
  dob                     date,
  age_years               smallint CHECK (age_years BETWEEN 0 AND 120),
  age_recorded_on         date,                       -- so a recorded age can be rolled forward
  mobile                  text NOT NULL CHECK (mobile ~ '^\+[1-9][0-9]{7,14}$'),  -- not unique: families share phones
  mobile_local            text GENERATED ALWAYS AS (right(mobile, 10)) STORED,    -- the 10 digits staff type
  mobile_relation         text CHECK (mobile_relation IN ('self','husband','parent','child','other_family','neighbour','asha','other')),
  is_resident             boolean NOT NULL DEFAULT true,
  location_id             uuid REFERENCES masterdata.location(id),     -- where she lives; may be empty for a non-resident
  registered_facility_id  uuid NOT NULL REFERENCES masterdata.facility(id),
  registered_by           uuid REFERENCES masterdata.app_user(id),     -- empty for imports
  group_id                uuid,                       -- links related members, e.g. mother and child; no family folder
  source                  text NOT NULL CHECK (source IN ('walk_in','asha_enrolment','rch_import','ncd_import','mpi','synthetic')),
  status                  text NOT NULL DEFAULT 'active' CHECK (status IN ('to_confirm','active','merged','inactive')),
  merged_into_id          uuid REFERENCES member.member(id),
  external_ref            text,
  created_at              timestamptz NOT NULL DEFAULT now(),
  updated_at              timestamptz NOT NULL DEFAULT now(),
  CHECK (dob IS NOT NULL OR age_years IS NOT NULL),
  CHECK (age_years IS NULL OR age_recorded_on IS NOT NULL),
  CHECK (NOT is_resident OR location_id IS NOT NULL),
  CHECK ((status = 'merged') = (merged_into_id IS NOT NULL))
);
CREATE UNIQUE INDEX member_mpi_uq ON member.member (mpi_id) WHERE mpi_id IS NOT NULL AND status <> 'merged';
CREATE INDEX member_location_idx ON member.member (location_id) WHERE is_resident;
CREATE INDEX member_registered_facility_idx ON member.member (registered_facility_id);
CREATE INDEX member_group_idx ON member.member (group_id) WHERE group_id IS NOT NULL;
-- Search: trigram on names, prefix on the local mobile number. Searches go through
-- member.search_members() (002), because under row-level security Postgres will not
-- use these indexes for a direct query.
CREATE INDEX member_name_trgm ON member.member USING gin (lower(name) gin_trgm_ops);
CREATE INDEX member_name_local_trgm ON member.member USING gin (name_local gin_trgm_ops) WHERE name_local IS NOT NULL;
CREATE INDEX member_mobile_prefix ON member.member (mobile_local text_pattern_ops);
CREATE TRIGGER member_touch_trg
  BEFORE UPDATE ON member.member
  FOR EACH ROW EXECUTE FUNCTION masterdata.touch_updated_at();

-- 11. Member-user mapping: the members an ASHA looks after.
--     The ASHAs of one village split their members among themselves by field logic we
--     cannot derive, so the village alone does not say whose member she is, and each ASHA
--     sees only the members mapped to her. Every other role sees what its facility covers
--     (several ANMs at one AAM see the same members), so none of them needs a mapping.
--     The role is not stored here: it is the user's role in user_role. One open mapping
--     per member: she has one ASHA at a time. Created for every resident member, even in
--     single-ASHA villages, so a reassignment is one closed row and one new row.
CREATE TABLE member.member_user (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id   uuid NOT NULL REFERENCES member.member(id),
  user_id     uuid NOT NULL REFERENCES masterdata.app_user(id),
  source      text NOT NULL DEFAULT 'manual' CHECK (source IN ('auto','manual','import')),
  valid_from  date NOT NULL DEFAULT current_date,
  valid_to    date,
  CHECK (valid_to IS NULL OR valid_to > valid_from),
  EXCLUDE USING gist (member_id WITH =, daterange(valid_from, valid_to) WITH &&)
);
CREATE INDEX member_user_member_idx ON member.member_user (member_id);
CREATE INDEX member_user_user_idx ON member.member_user (user_id) WHERE valid_to IS NULL;

-- Supporting member tables ------------------------------------------

CREATE TABLE member.member_identifier (
  member_id           uuid NOT NULL REFERENCES member.member(id),
  identifier_type_id  uuid NOT NULL REFERENCES member.identifier_type(id),
  value               text NOT NULL,
  verified            boolean NOT NULL DEFAULT false,
  verified_at         timestamptz,
  source              text,                       -- walk_in, rch_import, abdm, ...
  created_at          timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (member_id, identifier_type_id, value),
  UNIQUE (identifier_type_id, value)              -- one ABHA or RCH ID belongs to one member
);

-- One member, several programmes. Programme-specific fields start in details and
-- become columns once they settle.
CREATE TABLE member.member_programme (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id     uuid NOT NULL REFERENCES member.member(id),
  programme_id  uuid NOT NULL REFERENCES member.programme(id),
  status        text NOT NULL DEFAULT 'active' CHECK (status IN ('active','completed','exited')),
  enrolled_on   date NOT NULL DEFAULT current_date,
  ended_on      date,
  lmp           date,                             -- pregnancy programmes
  edd           date,
  risk_flags    text[] NOT NULL DEFAULT '{}',
  details       jsonb NOT NULL DEFAULT '{}',
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  CHECK ((status = 'active') = (ended_on IS NULL))
);
CREATE UNIQUE INDEX member_programme_active_uq ON member.member_programme (member_id, programme_id) WHERE status = 'active';
CREATE TRIGGER member_programme_touch_trg
  BEFORE UPDATE ON member.member_programme
  FOR EACH ROW EXECUTE FUNCTION masterdata.touch_updated_at();

-- Consent (OPHC-117): append-only, one row per consent given or withdrawn.
CREATE TABLE member.consent_event (
  id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  member_id             uuid NOT NULL REFERENCES member.member(id),
  purpose               text NOT NULL CHECK (purpose IN ('share_district','share_other_systems','reminders')),
  action                text NOT NULL CHECK (action IN ('given','withdrawn')),
  channel               text NOT NULL CHECK (channel IN ('in_app_verbal','in_app_signature','paper','otp')),
  wording_version       text NOT NULL,
  recorded_by           uuid REFERENCES masterdata.app_user(id),
  recorded_at_facility  uuid REFERENCES masterdata.facility(id),
  recorded_at           timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX consent_event_member_idx ON member.consent_event (member_id, purpose, recorded_at DESC);

CREATE VIEW member.current_consent AS
SELECT DISTINCT ON (member_id, purpose)
       member_id, purpose, (action = 'given') AS granted, wording_version, recorded_at
  FROM member.consent_event
 ORDER BY member_id, purpose, recorded_at DESC;

-- =====================================================================
-- auth (login: OTP the first time, then PIN or biometric unlocks a device-bound token)
-- =====================================================================

CREATE TABLE auth.otp_challenge (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  phone        text NOT NULL,
  code_hash    text NOT NULL,              -- never store the OTP itself
  channel      text NOT NULL CHECK (channel IN ('sms','whatsapp','stub')),
  attempts     smallint NOT NULL DEFAULT 0,
  expires_at   timestamptz NOT NULL,
  consumed_at  timestamptz,
  created_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX otp_challenge_phone_idx ON auth.otp_challenge (phone, created_at DESC);  -- rate limits

CREATE TABLE auth.refresh_token (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id         uuid NOT NULL REFERENCES masterdata.app_user(id),
  device_id       text NOT NULL,           -- generated on the phone, kept in secure storage
  token_hash      text NOT NULL UNIQUE,
  issued_at       timestamptz NOT NULL DEFAULT now(),
  expires_at      timestamptz NOT NULL,
  last_used_at    timestamptz,
  revoked_at      timestamptz,
  revoked_reason  text                     -- deactivated, pin_lockout, logout, rotated
);
CREATE INDEX refresh_token_user_idx ON auth.refresh_token (user_id) WHERE revoked_at IS NULL;

-- =====================================================================
-- audit (OPHC-48, OPHC-58): every search and read of a member
-- =====================================================================

CREATE TABLE audit.member_access (
  id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  at            timestamptz NOT NULL DEFAULT now(),
  user_id       uuid NOT NULL,
  facility_id   uuid,                      -- acting facility for shared logins
  action        text NOT NULL CHECK (action IN ('search','read','update','export')),
  found_by      text CHECK (found_by IN ('qr','name','phone','id','worklist','referral')),
  member_id     uuid,                      -- empty for a search row
  result_count  integer,                   -- search rows only; the search text is not stored
  request_id    text
);
CREATE INDEX member_access_member_idx ON audit.member_access (member_id, at DESC) WHERE member_id IS NOT NULL;
CREATE INDEX member_access_user_idx ON audit.member_access (user_id, at DESC);
-- Append-only: the app role gets INSERT and SELECT only (002_scope_and_rls.sql).
