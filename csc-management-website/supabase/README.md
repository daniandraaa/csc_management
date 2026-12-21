# Supabase schema — CSC Management

`csc_management_full_schema.sql` is the single, idempotent schema file for this app. Paste it into the
Supabase SQL Editor and run it. It is safe on a **new empty project** and on the **restored old project**.
The file header (in Indonesian) covers what it does, the backup step, and verification queries.

**Before running it on existing data, make a backup** (Dashboard → Database → Backups, or `pg_dump`).

## What it guarantees
- All-or-nothing: the whole file runs inside `BEGIN … COMMIT`.
- It never runs `DROP TABLE`, `DROP COLUMN`, `TRUNCATE` or `DELETE`. The only data updates are backfills
  of NULL `season_id` / `current_season_id` to the single "Dormant Sparks" season. These run only when
  exactly one season matches; otherwise the file raises a NOTICE and leaves the rows NULL.
- Tested to run twice in a row on PostgreSQL 15 without errors.

## Security model (read this)
The app logs in with a custom `members.password_hash` check **in the browser**, using the anon key.
It does not use Supabase Auth. The database can't identify users, so the RLS policies are permissive
for `anon`/`authenticated`, the same as before. Client-side `.eq('season_id', …)` filters are not
authorization. To get real per-season isolation, move login to Supabase Auth or to server routes,
then replace the `csc_app_client_access` policies with `auth.uid()` + `season_memberships` policies.

The database itself does enforce these rules:
- Rows in a season with `status = 'archived'` are read-only (trigger).
- `season_setup_invites` is closed to anon/authenticated and stores only SHA-256 token hashes.
- Only `service_role` (or the SQL Editor owner) can create invites.
- Clients can't `TRUNCATE` tables or `DELETE` from `seasons`.

## Renascent quick-setup
```sql
-- 1) SQL Editor (owner/service_role). The plaintext token is shown ONCE.
SELECT * FROM public.create_season_setup_invite(
  (SELECT id FROM public.seasons WHERE cabinet_name ILIKE '%renascent%' LIMIT 1),
  'chair@example.ac.id', 'Chair Name', interval '3 days');
-- 2) New chair (anon allowed; the 256-bit token is the credential):
SELECT * FROM public.validate_season_setup_invite('<token>');
SELECT * FROM public.redeem_season_setup_invite('<token>', 'Chair Name');
-- 3) The chair logs in normally: pick the Renascent period, pick their account, set a password.
```

## Tests (local Docker, not for production)
```bash
docker run -d --name csc-schema-test -e POSTGRES_PASSWORD=test -p 127.0.0.1:55432:5432 postgres:15
export PGPASSWORD=test; DSN="host=127.0.0.1 port=55432 user=postgres"
psql "$DSN dbname=postgres" -c "create database test_a"
psql "$DSN dbname=test_a" -v ON_ERROR_STOP=1 -f supabase/test/_supabase_stubs.sql
psql "$DSN dbname=test_a" -v ON_ERROR_STOP=1 -f supabase/csc_management_full_schema.sql   # run twice
psql "$DSN dbname=test_a" -v ON_ERROR_STOP=1 -f supabase/test/test_invites.sql
python3 supabase/test/coverage_check.py "$DSN dbname=test_a"      # code vs schema
supabase/test/test_legacy_upgrade.sh test_b                        # legacy files + dummy rows -> schema x2
docker rm -f csc-schema-test
```
`supabase/test/_supabase_stubs.sql` creates minimal fake `auth`/`storage` schemas and roles. **Never run
it on Supabase.**
