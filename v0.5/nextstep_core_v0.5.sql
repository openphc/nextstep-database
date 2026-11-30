-- Next Step core database, v0.5 (OPHC-173), 26 Nov 2026.
-- One file = 001_schema.sql + 002_scope_and_rls.sql + 003_reference_data.sql, in that order.
-- Run on an EMPTY database as a superuser (it creates two roles and three extensions).

-- ===== 001_schema.sql =====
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

-- ===== 002_scope_and_rls.sql =====
-- Next Step DB design v0.5 (OPHC-173): who sees which member, and row-level security.
--
-- Two different reaches, both resolved on the server from the login token, never from the app.
--
-- 1. The default view (worklists, lists, direct reads of the member table): a user sees a
--    member if
--      (a) she is a resident and her location is inside the user's locations, or
--      (b) she was registered at one of the user's facilities (this is how non-residents are
--          seen: only by the facility that registered them), or
--      (c) she is mapped to the user in member_user (this is how an ASHA sees hers).
--    Which of these apply depends on the user's roles:
--      - A role with assigned_members_only (the ASHA) sees only (c): the members mapped to
--        her. ASHAs of one village split their members among themselves, so the village does
--        not decide it.
--      - Any other role (ANM, PHC, SDH and DH logins) sees (a) and (b) through its facilities.
--        The user's facilities are her open user_facility rows; her locations are what those
--        facilities cover now (location_facility) and everything under them in the tree.
--        Several ANMs at one AAM, and the shared logins above them, see the same members.
--    Members referred to a facility will also appear on its landing page once the referral
--    tables exist (v1).
--
-- 2. Search: a user at any facility, except an ASHA, can find any member within her district
--    (the location level flagged is_search_boundary), by name, phone, ABHA or QR slip, with
--    no OTP or other check, and open her full details read-only. A facility's district is the
--    ancestor of that level above the places it covers, so every facility needs at least one
--    coverage row. An ASHA cannot search beyond her mapped members. Every search and every
--    open is written to the audit log with how the member was found. Editing a member stays
--    inside the default view.

-- ---------------------------------------------------------------------
-- Scope resolution. The API calls this once per login (and caches it), then applies it per
-- transaction with masterdata.apply_scope(). A user whose roles are all assigned_members_only
-- gets empty lists: she reads through member_user only.
--   location_ids, facility_ids              : the default view
--   search_location_ids, search_facility_ids: everything in the user's district(s)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION masterdata.user_scope(p_user_id uuid, p_on date DEFAULT current_date)
RETURNS TABLE (location_ids uuid[], facility_ids uuid[],
               search_location_ids uuid[], search_facility_ids uuid[])
LANGUAGE sql STABLE AS $$
  WITH facility_access AS (
    -- true if the user holds at least one open role that sees by facility
    SELECT EXISTS (
      SELECT 1
        FROM masterdata.user_role ur
        JOIN masterdata.role r ON r.id = ur.role_id AND r.is_active AND NOT r.assigned_members_only
        JOIN masterdata.app_user u ON u.id = ur.user_id AND u.is_active
       WHERE ur.user_id = p_user_id
         AND ur.valid_from <= p_on AND (ur.valid_to IS NULL OR ur.valid_to > p_on)
    ) AS ok
  ),
  fac AS (
    SELECT DISTINCT uf.facility_id
      FROM masterdata.user_facility uf
      JOIN masterdata.facility f ON f.id = uf.facility_id AND f.is_active
     WHERE uf.user_id = p_user_id
       AND uf.valid_from <= p_on AND (uf.valid_to IS NULL OR uf.valid_to > p_on)
       AND (SELECT ok FROM facility_access)
  ),
  covered AS (
    -- the places the user's facilities cover now
    SELECT DISTINCT lf.location_id
      FROM fac
      JOIN masterdata.location_facility lf ON lf.facility_id = fac.facility_id
     WHERE lf.valid_from <= p_on AND (lf.valid_to IS NULL OR lf.valid_to > p_on)
  ),
  own_locations AS (
    SELECT DISTINCT l.id
      FROM covered c
      JOIN masterdata.location root ON root.id = c.location_id
      JOIN masterdata.location l ON l.path <@ root.path AND l.is_active
  ),
  boundary_roots AS (
    -- the district (or whichever level is the search boundary) above each covered place
    SELECT DISTINCT b.id, b.path
      FROM covered c
      JOIN masterdata.location cl ON cl.id = c.location_id
      JOIN masterdata.location b ON b.path @> cl.path
      JOIN masterdata.location_type t ON t.id = b.location_type_id AND t.is_search_boundary
  ),
  search_locations AS (
    SELECT DISTINCT l.id
      FROM boundary_roots b
      JOIN masterdata.location l ON l.path <@ b.path AND l.is_active
  )
  SELECT coalesce((SELECT array_agg(id) FROM own_locations), '{}'),
         coalesce((SELECT array_agg(facility_id) FROM fac), '{}'),
         coalesce((SELECT array_agg(id) FROM search_locations), '{}'),
         coalesce((SELECT array_agg(DISTINCT lf.facility_id)
                     FROM masterdata.location_facility lf
                     JOIN search_locations s ON s.id = lf.location_id
                    WHERE lf.valid_from <= p_on AND (lf.valid_to IS NULL OR lf.valid_to > p_on)), '{}');
$$;

-- Sets the scope for the current transaction only (SET LOCAL semantics).
CREATE OR REPLACE FUNCTION masterdata.apply_scope(
  p_location_ids uuid[], p_facility_ids uuid[], p_user_id uuid,
  p_search_location_ids uuid[] DEFAULT '{}', p_search_facility_ids uuid[] DEFAULT '{}')
RETURNS void LANGUAGE sql AS $$
  SELECT set_config('app.scope_locations', p_location_ids::text, true),
         set_config('app.scope_facilities', p_facility_ids::text, true),
         set_config('app.search_locations', p_search_location_ids::text, true),
         set_config('app.search_facilities', p_search_facility_ids::text, true),
         set_config('app.user_id', p_user_id::text, true);
$$;

-- Helpers used by the policies and functions. An unset scope means an empty scope: no rows.
CREATE OR REPLACE FUNCTION masterdata.scope_locations() RETURNS uuid[]
LANGUAGE sql STABLE AS $$
  SELECT coalesce(nullif(current_setting('app.scope_locations', true), ''), '{}')::uuid[]
$$;
CREATE OR REPLACE FUNCTION masterdata.scope_facilities() RETURNS uuid[]
LANGUAGE sql STABLE AS $$
  SELECT coalesce(nullif(current_setting('app.scope_facilities', true), ''), '{}')::uuid[]
$$;
CREATE OR REPLACE FUNCTION masterdata.scope_search_locations() RETURNS uuid[]
LANGUAGE sql STABLE AS $$
  SELECT coalesce(nullif(current_setting('app.search_locations', true), ''), '{}')::uuid[]
$$;
CREATE OR REPLACE FUNCTION masterdata.scope_search_facilities() RETURNS uuid[]
LANGUAGE sql STABLE AS $$
  SELECT coalesce(nullif(current_setting('app.search_facilities', true), ''), '{}')::uuid[]
$$;

-- ---------------------------------------------------------------------
-- Roles. The API connects as nextstep_app (RLS applies). Loaders, imports and
-- migrations use nextstep_system (bypasses RLS). Neither is a superuser.
-- ---------------------------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'nextstep_app') THEN
    CREATE ROLE nextstep_app NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'nextstep_system') THEN
    CREATE ROLE nextstep_system NOLOGIN BYPASSRLS;
  END IF;
END $$;

GRANT USAGE ON SCHEMA masterdata, member, auth, audit TO nextstep_app, nextstep_system;
GRANT SELECT ON ALL TABLES IN SCHEMA masterdata TO nextstep_app;
GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA member TO nextstep_app;
GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA auth TO nextstep_app;
GRANT SELECT, INSERT ON audit.member_access TO nextstep_app;          -- append-only
GRANT ALL ON ALL TABLES IN SCHEMA masterdata, member, auth TO nextstep_system;
GRANT SELECT, INSERT ON audit.member_access TO nextstep_system;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA masterdata TO nextstep_app, nextstep_system;

-- ---------------------------------------------------------------------
-- The members mapped to the current user (rule c). It runs as nextstep_system so that
-- reading member_user inside the member policy does not loop back into row-level
-- security. A deactivated user gets none.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION member.assigned_member_ids() RETURNS SETOF uuid
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT mu.member_id
    FROM member.member_user mu
    JOIN masterdata.app_user u ON u.id = mu.user_id AND u.is_active
   WHERE mu.user_id = nullif(current_setting('app.user_id', true), '')::uuid
     AND mu.valid_from <= current_date AND (mu.valid_to IS NULL OR mu.valid_to > current_date)
$$;
ALTER FUNCTION member.assigned_member_ids() OWNER TO nextstep_system;
REVOKE ALL ON FUNCTION member.assigned_member_ids() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION member.assigned_member_ids() TO nextstep_app;

-- ---------------------------------------------------------------------
-- Row-level security on member data: the default view only. Search and open_member() below
-- are the wider, audited path.
-- ---------------------------------------------------------------------
ALTER TABLE member.member ENABLE ROW LEVEL SECURITY;
ALTER TABLE member.member FORCE ROW LEVEL SECURITY;

CREATE POLICY member_in_scope ON member.member
  FOR ALL TO nextstep_app
  USING (
        (is_resident AND location_id = ANY (masterdata.scope_locations()))
     OR registered_facility_id = ANY (masterdata.scope_facilities())
     OR id IN (SELECT member.assigned_member_ids())
  )
  WITH CHECK (
        (is_resident AND location_id = ANY (masterdata.scope_locations()))
     OR registered_facility_id = ANY (masterdata.scope_facilities())
     OR id IN (SELECT member.assigned_member_ids())
  );

-- Child tables: visible when the parent member is visible. The subquery runs
-- under the caller's RLS on member.member, so it inherits the same rule.
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['member_user','member_identifier','member_programme','consent_event'] LOOP
    EXECUTE format('ALTER TABLE member.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('ALTER TABLE member.%I FORCE ROW LEVEL SECURITY', t);
    EXECUTE format($p$
      CREATE POLICY %I ON member.%I FOR ALL TO nextstep_app
        USING (EXISTS (SELECT 1 FROM member.member m WHERE m.id = member_id))
        WITH CHECK (EXISTS (SELECT 1 FROM member.member m WHERE m.id = member_id))
    $p$, t || '_via_member', t);
  END LOOP;
END $$;

-- The system role bypasses RLS; give it explicit permissive policies too, so
-- FORCE ROW LEVEL SECURITY does not lock out a table owner that is not BYPASSRLS.
CREATE POLICY member_system ON member.member FOR ALL TO nextstep_system USING (true) WITH CHECK (true);

-- ---------------------------------------------------------------------
-- Registering a member. An ASHA cannot insert a member directly: until she is mapped
-- the member is not hers to see, and letting her map herself to any member would let
-- her read anyone. So registration goes through this function. It checks that the user
-- works at the facility and that a resident lives where she may register (anywhere in the
-- user's district, or what the facility covers), inserts the member, and maps her to the new
-- member if her role is assigned_members_only. Other users may still insert directly,
-- within the policy.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION member.register_member(
  p_name text, p_sex text, p_mobile text, p_facility_id uuid,
  p_is_resident boolean, p_location_id uuid DEFAULT NULL,
  p_age_years smallint DEFAULT NULL, p_dob date DEFAULT NULL,
  p_relative_name text DEFAULT NULL, p_source text DEFAULT 'walk_in')
RETURNS uuid
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  uid       uuid := nullif(current_setting('app.user_id', true), '')::uuid;
  new_id    uuid;
  own_only  boolean;
BEGIN
  IF uid IS NULL THEN
    RAISE EXCEPTION 'no user scope set' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM masterdata.user_facility uf
                  WHERE uf.user_id = uid AND uf.facility_id = p_facility_id
                    AND uf.valid_from <= current_date AND (uf.valid_to IS NULL OR uf.valid_to > current_date)) THEN
    RAISE EXCEPTION 'the user does not work at this facility' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_is_resident AND NOT coalesce(
       p_location_id = ANY (masterdata.scope_locations() || masterdata.scope_search_locations())
    OR EXISTS (SELECT 1
                 FROM masterdata.location_facility lf
                 JOIN masterdata.location root ON root.id = lf.location_id
                 JOIN masterdata.location l ON l.path <@ root.path
                WHERE lf.facility_id = p_facility_id AND l.id = p_location_id
                  AND lf.valid_from <= current_date AND (lf.valid_to IS NULL OR lf.valid_to > current_date)), false) THEN
    RAISE EXCEPTION 'this location is outside the area the user may register in' USING ERRCODE = 'insufficient_privilege';
  END IF;

  INSERT INTO member.member (name, relative_name, sex, age_years, age_recorded_on, dob, mobile,
                             is_resident, location_id, registered_facility_id, registered_by, source)
  VALUES (p_name, p_relative_name, p_sex, p_age_years,
          CASE WHEN p_age_years IS NOT NULL THEN current_date END, p_dob, p_mobile,
          p_is_resident, p_location_id, p_facility_id, uid, p_source)
  RETURNING id INTO new_id;

  SELECT EXISTS (SELECT 1
                   FROM masterdata.user_role ur
                   JOIN masterdata.role r ON r.id = ur.role_id AND r.is_active AND r.assigned_members_only
                  WHERE ur.user_id = uid
                    AND ur.valid_from <= current_date AND (ur.valid_to IS NULL OR ur.valid_to > current_date))
    INTO own_only;
  IF own_only THEN
    INSERT INTO member.member_user (member_id, user_id, source) VALUES (new_id, uid, 'auto');
  END IF;
  RETURN new_id;
END $$;

ALTER FUNCTION member.register_member(text, text, text, uuid, boolean, uuid, smallint, date, text, text) OWNER TO nextstep_system;
REVOKE ALL ON FUNCTION member.register_member(text, text, text, uuid, boolean, uuid, smallint, date, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION member.register_member(text, text, text, uuid, boolean, uuid, smallint, date, text, text) TO nextstep_app;

-- ---------------------------------------------------------------------
-- Member search (OPHC-175, OPHC-72).
-- Under row-level security Postgres does not use the trigram or prefix indexes for a direct
-- query, because the search operators are not "leakproof"; a test with 60,000 members in
-- scope took about 1 s per search. This function applies the search rule explicitly, so the
-- indexes are used, and writes the audit row in the same call. It has one branch for the
-- user's district (her default scope plus everything in her search boundary) and one for the
-- members mapped to her (an ASHA's only branch). It runs as nextstep_system (owner), reads
-- the scope from the transaction settings set by apply_scope(), and returns nothing if no
-- user is set.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION member.search_members(p_query text, p_limit integer DEFAULT 20)
RETURNS TABLE (id uuid, name text, relative_name text, sex text, age_years smallint,
               mobile_local text, village text, is_resident boolean, score real)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  q        text := lower(btrim(coalesce(p_query, '')));
  uid      uuid := nullif(current_setting('app.user_id', true), '')::uuid;
  locs     uuid[] := masterdata.scope_locations() || masterdata.scope_search_locations();
  facs     uuid[] := masterdata.scope_facilities() || masterdata.scope_search_facilities();
  by_phone boolean := q ~ '^[0-9]{2,10}$';
  assigned uuid[];
  n        integer;
BEGIN
  IF length(q) < 2 OR uid IS NULL THEN
    RETURN;
  END IF;
  p_limit := least(greatest(p_limit, 1), 50);
  -- The members mapped to the user, read once. A user with none skips the second branch.
  assigned := ARRAY(SELECT member.assigned_member_ids());

  RETURN QUERY
  SELECT r.id, r.name, r.relative_name, r.sex, r.age_years, r.mobile_local, r.village, r.is_resident, r.score
    FROM (
      SELECT m.id, m.name, m.relative_name, m.sex, m.age_years, m.mobile_local,
             l.name AS village, m.is_resident,
             CASE WHEN by_phone THEN 1.0::real ELSE similarity(lower(m.name), q) END AS score
        FROM member.member m
        LEFT JOIN masterdata.location l ON l.id = m.location_id
       WHERE m.status IN ('active','to_confirm')
         AND (   (m.is_resident AND m.location_id = ANY (locs))
              OR m.registered_facility_id = ANY (facs))
         AND CASE WHEN by_phone
                  THEN m.mobile_local LIKE q || '%'
                  ELSE (lower(m.name) LIKE '%' || q || '%' OR lower(m.name) % q)
             END
      UNION ALL
      SELECT m.id, m.name, m.relative_name, m.sex, m.age_years, m.mobile_local,
             l.name AS village, m.is_resident,
             CASE WHEN by_phone THEN 1.0::real ELSE similarity(lower(m.name), q) END AS score
        FROM member.member m
        LEFT JOIN masterdata.location l ON l.id = m.location_id
       WHERE m.status IN ('active','to_confirm')
         AND cardinality(assigned) > 0 AND m.id = ANY (assigned)
         -- not already returned by the first branch (UNION ALL does not remove duplicates)
         AND NOT ((m.is_resident AND m.location_id = ANY (locs)) OR m.registered_facility_id = ANY (facs))
         AND CASE WHEN by_phone
                  THEN m.mobile_local LIKE q || '%'
                  ELSE (lower(m.name) LIKE '%' || q || '%' OR lower(m.name) % q)
             END
    ) r
   ORDER BY r.score DESC, r.name
   LIMIT p_limit;

  GET DIAGNOSTICS n = ROW_COUNT;
  INSERT INTO audit.member_access (user_id, action, found_by, result_count)
  VALUES (uid, 'search', CASE WHEN by_phone THEN 'phone' ELSE 'name' END, n);
END $$;

ALTER FUNCTION member.search_members(text, integer) OWNER TO nextstep_system;
REVOKE ALL ON FUNCTION member.search_members(text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION member.search_members(text, integer) TO nextstep_app;

-- ---------------------------------------------------------------------
-- Open a member found by search: her full details, read-only, with no OTP or other check.
-- The reach is the same as search (the user's district, or her mapped members for an ASHA).
-- Each open is written to the audit log with how she was found (qr, name, phone or id).
-- A member outside the reach returns no row. Editing stays inside the default view.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION member.open_member(p_member_id uuid, p_found_by text DEFAULT 'id')
RETURNS SETOF member.member
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  uid   uuid := nullif(current_setting('app.user_id', true), '')::uuid;
  locs  uuid[] := masterdata.scope_locations() || masterdata.scope_search_locations();
  facs  uuid[] := masterdata.scope_facilities() || masterdata.scope_search_facilities();
  n     integer;
BEGIN
  IF uid IS NULL THEN
    RETURN;
  END IF;
  RETURN QUERY
  SELECT m.*
    FROM member.member m
   WHERE m.id = p_member_id
     AND m.status IN ('active','to_confirm')
     AND (   (m.is_resident AND m.location_id = ANY (locs))
          OR m.registered_facility_id = ANY (facs)
          OR m.id IN (SELECT member.assigned_member_ids()));
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n > 0 THEN
    INSERT INTO audit.member_access (user_id, action, found_by, member_id)
    VALUES (uid, 'read', p_found_by, p_member_id);
  END IF;
END $$;

ALTER FUNCTION member.open_member(uuid, text) OWNER TO nextstep_system;
REVOKE ALL ON FUNCTION member.open_member(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION member.open_member(uuid, text) TO nextstep_app;

-- ===== 003_reference_data.sql =====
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
