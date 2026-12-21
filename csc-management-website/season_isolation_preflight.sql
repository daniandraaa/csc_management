-- CSC season isolation: READ-ONLY preflight, no credentials or member PII returned.
-- Run ALL in Supabase SQL Editor and export each result set.
-- This is NOT a migration and does not fix isolation by itself.
BEGIN TRANSACTION READ ONLY;
SET LOCAL statement_timeout = '30s';

-- 1. Exact deployed columns (missing ownership columns must not be guessed).
SELECT table_name, column_name, data_type, is_nullable, column_default
FROM information_schema.columns
WHERE table_schema = 'public'
ORDER BY table_name, ordinal_position;

-- 2. All public table policies, including permissive policies that OR together.
SELECT schemaname, tablename, policyname, permissive, roles, cmd, qual, with_check
FROM pg_policies WHERE schemaname = 'public'
ORDER BY tablename, policyname;

-- 3. RLS enabled/forced state.
SELECT c.relname AS table_name, c.relrowsecurity, c.relforcerowsecurity
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public' AND c.relkind IN ('r','p')
ORDER BY c.relname;

-- 4. Constraints and standalone indexes (including global email/NIM uniqueness).
SELECT c.relname AS table_name, k.conname, k.contype,
       pg_get_constraintdef(k.oid) AS definition
FROM pg_constraint k JOIN pg_class c ON c.oid = k.conrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public' ORDER BY c.relname, k.conname;
SELECT tablename, indexname, indexdef FROM pg_indexes
WHERE schemaname = 'public' ORDER BY tablename, indexname;

-- 5. Effective table/column grants: anonymous access must be reviewed.
SELECT grantee, table_name, privilege_type
FROM information_schema.role_table_grants
WHERE table_schema = 'public' AND grantee IN ('anon','authenticated','PUBLIC')
ORDER BY table_name, grantee, privilege_type;
SELECT grantee, table_name, column_name, privilege_type
FROM information_schema.column_privileges
WHERE table_schema = 'public' AND grantee IN ('anon','authenticated','PUBLIC')
  AND column_name IN ('password_hash','has_set_password','season_id','current_season_id','auth_user_id')
ORDER BY table_name, column_name, grantee;

-- 6. Season IDs/status only; avoids names/emails/passwords from member records.
SELECT id, name, is_active, to_jsonb(s)->>'status' AS status
FROM public.seasons s ORDER BY id;
SELECT COUNT(*) AS total_seasons,
       COUNT(*) FILTER (WHERE is_active) AS active_seasons
FROM public.seasons;

-- 7. Ownership distribution compatible with either ownership column version.
SELECT to_jsonb(m)->>'season_id' AS season_id,
       to_jsonb(m)->>'current_season_id' AS current_season_id,
       COUNT(*) AS account_count
FROM public.members m GROUP BY 1,2 ORDER BY 1,2;
SELECT COUNT(*) AS conflicting_owner_columns
FROM public.members m
WHERE to_jsonb(m)->>'season_id' IS NOT NULL
  AND to_jsonb(m)->>'current_season_id' IS NOT NULL
  AND to_jsonb(m)->>'season_id' <> to_jsonb(m)->>'current_season_id';

-- 8. Membership/account inconsistency counts only, no personal identifiers.
SELECT COUNT(*) AS accounts_with_multiple_season_memberships
FROM (SELECT member_id FROM public.season_memberships
      GROUP BY member_id HAVING COUNT(DISTINCT season_id) > 1) x;
SELECT COUNT(*) AS membership_owner_mismatches
FROM public.season_memberships sm JOIN public.members m ON m.id = sm.member_id
WHERE COALESCE(to_jsonb(m)->>'season_id', to_jsonb(m)->>'current_season_id') IS DISTINCT FROM sm.season_id::text;
SELECT COUNT(*) AS orphan_memberships
FROM public.season_memberships sm LEFT JOIN public.members m ON m.id = sm.member_id
WHERE m.id IS NULL;
COMMIT;
