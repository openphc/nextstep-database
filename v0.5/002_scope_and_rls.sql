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
