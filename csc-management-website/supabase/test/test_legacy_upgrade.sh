#!/bin/bash
# TEST-ONLY. Test B: legacy schema + legacy migrations + dummy rows -> full schema (x2).
# Requires: postgres reachable via $PGDSN_BASE (default docker on 127.0.0.1:55432, PGPASSWORD set).
set -u
WEB="$(cd "$(dirname "$0")/../.." && pwd)"
ROOT="$(cd "$WEB/.." && pwd)"
DB=${1:-test_b}
BASE="host=127.0.0.1 port=55432 user=postgres"
P() { psql "$BASE dbname=$DB" -X -q -v ON_ERROR_STOP=1 "$@"; }

psql "$BASE dbname=postgres" -X -q -c "DROP DATABASE IF EXISTS $DB" -c "CREATE DATABASE $DB" >/dev/null 2>&1
P -f "$WEB/supabase/test/_supabase_stubs.sql" >/dev/null 2>&1 && echo "stubs: ok"

LEGACY=(
  supabase-schema.sql schema-update.sql setup-complete.sql schema-update-v2.sql setup-orders.sql setup-pr.sql
  fitur-1-2-3-migration.sql fitur-mitra-ekspansi.sql operating-systems-migration.sql operating-fix-migration.sql
  admin-features-migration.sql admin-revision-system-migration.sql migration_kas_reimbursement.sql
  update-attendance-schema.sql external-attendance-fix.sql fix-external-phone.sql timeline-fix-migration.sql
  timeline-decision-link-migration.sql media_partner_mou_migration.sql fix-member-management.sql fix-roles.sql
  fix-rls.sql fix-all-delete-policies.sql fix-delete-v2.sql fix-admin-reviews.sql fix-admin-reviews-delete.sql
  fix-pr-deletion.sql fix-reimbursement-delete.sql update_schema.sql ../create_ai_faqs.sql ../create_sop_logs.sql
  ../setup_storage.sql migration_multi_season_architecture.sql migration_fix_manager_role.sql
  migration_season_isolation_archive.sql migration_enforce_rls_season_isolation.sql
)
for f in "${LEGACY[@]}"; do
  out=$(P -1 -f "$WEB/$f" 2>&1); rc=$?
  if [ $rc -eq 0 ]; then echo "legacy $f: ok"; else echo "legacy $f: FAILED (rolled back) -> $(echo "$out" | grep -m1 ERROR | sed -E 's/^psql:[^:]+:[0-9]+: //')"; fi
done

# Dummy rows WITHOUT season_id (tables that lacked the column, plus NULLs where it existed)
P <<'SQL'
INSERT INTO members (full_name, nim, role, department) VALUES ('Dummy Legacy Member', '000', 'Staff', 'Operating');
UPDATE members SET current_season_id = NULL WHERE full_name = 'Dummy Legacy Member';
INSERT INTO documents (title, type) VALUES ('Dummy doc 1', 'incoming'), ('Dummy doc 2', 'outgoing');
INSERT INTO business_partners (company_name) VALUES ('Dummy Partner');
INSERT INTO attendance_sessions (source_type, title, event_date) VALUES ('event', 'Dummy session', CURRENT_DATE);
INSERT INTO programs (name) VALUES ('Dummy program');
UPDATE programs SET season_id = NULL WHERE name = 'Dummy program';
INSERT INTO timeline_entries (title) VALUES ('Dummy timeline');
SQL

COUNT_SQL="SELECT string_agg(format('%s=%s', c.relname, (xpath('/row/n/text()', query_to_xml(format('select count(*) as n from public.%I', c.relname), false, true, '')))[1]::text), ' ' ORDER BY c.relname)
FROM pg_class c WHERE c.relnamespace='public'::regnamespace AND c.relkind='r'"
before=$(P -A -t -c "$COUNT_SQL")
echo "row counts before: $before"

for run in 1 2; do
  out=$(P -f "$WEB/supabase/csc_management_full_schema.sql" 2>&1); rc=$?
  echo "full schema run $run: exit=$rc"
  echo "$out" | grep -E "ERROR|NOTICE" | grep -v "already exists, skipping\|does not exist, skipping" | sed -E 's/^psql:[^:]+:([0-9]+): /  L\1: /'
done

after=$(P -A -t -c "$COUNT_SQL")
echo "row counts after : $after"
python3 - "$before" "$after" <<'PY'
import sys
b = dict(x.split('=') for x in sys.argv[1].split())
a = dict(x.split('=') for x in sys.argv[2].split())
changed = {k: (b[k], a.get(k)) for k in b if b[k] != a.get(k)}
new = {k: a[k] for k in a if k not in b}
print('pre-existing tables with changed row counts:', changed or 'none')
print('new tables (row counts):', new)
PY
P -c "SELECT s.cabinet_name, s.status, s.is_active,
  (SELECT count(*) FROM documents d WHERE d.season_id = s.id) AS documents,
  (SELECT count(*) FROM business_partners b WHERE b.season_id = s.id) AS partners,
  (SELECT count(*) FROM attendance_sessions a WHERE a.season_id = s.id) AS att_sessions,
  (SELECT count(*) FROM programs p WHERE p.season_id = s.id) AS programs,
  (SELECT count(*) FROM members m WHERE m.current_season_id = s.id) AS members,
  (SELECT count(*) FROM season_memberships sm WHERE sm.season_id = s.id) AS memberships
  FROM seasons s ORDER BY year_start"
P -A -t -c "SELECT 'null season_id left: documents=' || (SELECT count(*) FROM documents WHERE season_id IS NULL)
  || ' programs=' || (SELECT count(*) FROM programs WHERE season_id IS NULL)
  || ' members.current_season_id=' || (SELECT count(*) FROM members WHERE current_season_id IS NULL)
  || ' members_without_membership=' || (SELECT count(*) FROM members m WHERE NOT EXISTS (SELECT 1 FROM season_memberships sm WHERE sm.member_id=m.id AND sm.season_id=m.current_season_id))"
