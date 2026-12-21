-- TEST-ONLY: exercises season setup invite functions (run after the full schema).
\set ON_ERROR_STOP 1
SET client_min_messages = warning;

-- privileges: anon must NOT be able to create invites nor read the invites table
SELECT 'anon_can_create_invite' AS check, has_function_privilege('anon', 'public.create_season_setup_invite(uuid,text,text,interval)', 'EXECUTE') AS value
UNION ALL SELECT 'anon_can_redeem', has_function_privilege('anon', 'public.redeem_season_setup_invite(text,text,text,text)', 'EXECUTE')
UNION ALL SELECT 'anon_can_select_invites', has_table_privilege('anon', 'public.season_setup_invites', 'SELECT')
UNION ALL SELECT 'service_role_can_create', has_function_privilege('service_role', 'public.create_season_setup_invite(uuid,text,text,interval)', 'EXECUTE');

CREATE TEMP TABLE t_invite AS
SELECT * FROM public.create_season_setup_invite(
  (SELECT id FROM public.seasons WHERE cabinet_name = 'Renascent'), 'Ketua.Baru@Example.test', 'Ketua Baru', interval '1 day');
GRANT SELECT ON t_invite TO anon;
SELECT 'token_len' AS check, length(setup_token)::text AS value FROM t_invite
UNION ALL SELECT 'plaintext_stored', (EXISTS (SELECT 1 FROM public.season_setup_invites i JOIN t_invite t ON t.invite_id = i.id WHERE i.token_hash = t.setup_token))::text
UNION ALL SELECT 'hash_matches_sha256', (EXISTS (SELECT 1 FROM public.season_setup_invites i JOIN t_invite t ON t.invite_id = i.id WHERE i.token_hash = encode(extensions.digest(t.setup_token, 'sha256'), 'hex')))::text;

SELECT 'validate_before' AS check, is_valid, reason, season_cabinet_name FROM t_invite, public.validate_season_setup_invite(setup_token);

-- 1st redeem as anon (the browser role) -> success
SET ROLE anon;
SELECT 'redeem_1' AS check, r.redeemed_member_id IS NOT NULL AS ok FROM t_invite, public.redeem_season_setup_invite(setup_token, NULL, NULL, '1301999999') r;
-- anon cannot read invites table directly
DO $$ BEGIN PERFORM 1 FROM public.season_setup_invites; RAISE EXCEPTION 'anon could read invites'; EXCEPTION WHEN insufficient_privilege THEN RAISE WARNING 'OK anon select on season_setup_invites denied'; END $$;
DO $$ BEGIN PERFORM public.create_season_setup_invite((SELECT id FROM public.seasons LIMIT 1)); RAISE EXCEPTION 'anon could create invite'; EXCEPTION WHEN insufficient_privilege THEN RAISE WARNING 'OK anon create_season_setup_invite denied'; END $$;
RESET ROLE;

SELECT 'chair_member' AS check, m.full_name, m.email, m.role, s.cabinet_name, sm.role AS membership_role, sm.is_active, m.has_set_password
FROM public.members m JOIN public.seasons s ON s.id = m.current_season_id
JOIN public.season_memberships sm ON sm.member_id = m.id AND sm.season_id = m.current_season_id
WHERE m.email = 'ketua.baru@example.test';

-- 2nd redeem -> must fail
DO $$ DECLARE tok text; BEGIN
  SELECT setup_token INTO tok FROM t_invite;
  BEGIN
    PERFORM public.redeem_season_setup_invite(tok, 'Someone Else');
    RAISE EXCEPTION 'SECOND REDEEM SUCCEEDED (bug)';
  EXCEPTION WHEN invalid_authorization_specification THEN RAISE WARNING 'OK second redeem rejected: %', SQLERRM;
  END;
END $$;

-- expired token -> must fail
CREATE TEMP TABLE t_invite2 AS
SELECT * FROM public.create_season_setup_invite((SELECT id FROM public.seasons WHERE cabinet_name = 'Renascent'), NULL, 'X', interval '10 minutes');
UPDATE public.season_setup_invites SET expires_at = now() - interval '1 second' WHERE id = (SELECT invite_id FROM t_invite2);
SELECT 'validate_expired' AS check, is_valid, reason FROM t_invite2, public.validate_season_setup_invite(setup_token);
DO $$ DECLARE tok text; BEGIN
  SELECT setup_token INTO tok FROM t_invite2;
  BEGIN
    PERFORM public.redeem_season_setup_invite(tok, 'Late Person');
    RAISE EXCEPTION 'EXPIRED REDEEM SUCCEEDED (bug)';
  EXCEPTION WHEN invalid_authorization_specification THEN RAISE WARNING 'OK expired redeem rejected: %', SQLERRM;
  END;
END $$;

-- garbage token -> must fail
DO $$ BEGIN
  PERFORM public.redeem_season_setup_invite(repeat('a', 64), 'Nobody');
  RAISE EXCEPTION 'GARBAGE REDEEM SUCCEEDED (bug)';
EXCEPTION WHEN invalid_authorization_specification THEN RAISE WARNING 'OK unknown token rejected: %', SQLERRM;
END $$;

SELECT 'invites_state' AS check, count(*) AS total, count(used_at) AS used FROM public.season_setup_invites;

-- archived-season guard + season_id auto-fill
SET ROLE anon;
INSERT INTO public.programs (name, created_by) SELECT 'Proker Renascent', id FROM public.members WHERE email = 'ketua.baru@example.test';
RESET ROLE;
SELECT 'program_season_from_actor' AS check, s.cabinet_name FROM public.programs p JOIN public.seasons s ON s.id = p.season_id WHERE p.name = 'Proker Renascent';
INSERT INTO public.programs (name) VALUES ('Proker tanpa pelaku');
SELECT 'program_season_default_active' AS check, s.cabinet_name FROM public.programs p JOIN public.seasons s ON s.id = p.season_id WHERE p.name = 'Proker tanpa pelaku';
INSERT INTO public.program_kpis (program_id, indicator, target_value) SELECT id, 'KPI', 10 FROM public.programs WHERE name = 'Proker Renascent';
SELECT 'kpi_season_from_parent' AS check, s.cabinet_name, k.target, k."current" FROM public.program_kpis k JOIN public.seasons s ON s.id = k.season_id;
UPDATE public.seasons SET status = 'archived' WHERE cabinet_name = 'Renascent';
DO $$ BEGIN
  UPDATE public.programs SET name = 'edit' WHERE name = 'Proker Renascent';
  RAISE EXCEPTION 'ARCHIVED WRITE SUCCEEDED (bug)';
EXCEPTION WHEN insufficient_privilege THEN RAISE WARNING 'OK archived-season write rejected: %', SQLERRM;
END $$;
UPDATE public.seasons SET status = 'planning' WHERE cabinet_name = 'Renascent';

-- single active season: activating Renascent (as anon, like the BOE page) deactivates Dormant Sparks
SET ROLE anon;
UPDATE public.seasons SET status = 'active', is_active = true WHERE cabinet_name = 'Renascent';
RESET ROLE;
SELECT 'active_after_switch' AS check, string_agg(cabinet_name, ',') FROM public.seasons WHERE is_active;
UPDATE public.seasons SET status = 'active', is_active = true WHERE cabinet_name = 'The Dormant Sparks';
UPDATE public.seasons SET status = 'planning' WHERE cabinet_name = 'Renascent';
SELECT 'active_restored' AS check, string_agg(cabinet_name, ',') FROM public.seasons WHERE is_active;
-- anon cannot delete seasons
SET ROLE anon;
DO $$ BEGIN DELETE FROM public.seasons; RAISE EXCEPTION 'anon could delete seasons'; EXCEPTION WHEN insufficient_privilege THEN RAISE WARNING 'OK anon delete on seasons denied'; END $$;
RESET ROLE;
