#!/usr/bin/env python3
"""Cross-check Supabase usage in app code against a live database schema.

Usage (from csc-management-website/):
  PGPASSWORD=... python3 supabase/test/coverage_check.py "host=127.0.0.1 port=55432 user=postgres dbname=test_a"
Exit code 1 if any table/column/RPC/bucket used by the code is missing.
"""
import json
import os
import re
import subprocess
import sys
from collections import defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))


def psql(dsn, sql):
    out = subprocess.run(['psql', dsn, '-X', '-A', '-t', '-F', '\t', '-c', sql],
                         check=True, capture_output=True, text=True).stdout
    return [line.split('\t') for line in out.splitlines() if line.strip()]


def main():
    dsn = sys.argv[1]
    usage = json.loads(subprocess.run([sys.executable, os.path.join(HERE, 'extract_code_usage.py')],
                                      check=True, capture_output=True, text=True).stdout)
    cols = defaultdict(set)
    for t, c in psql(dsn, "SELECT table_name, column_name FROM information_schema.columns WHERE table_schema='public'"):
        cols[t].add(c)
    fks = []  # (conname, child_table, child_col, parent_table)
    for row in psql(dsn, """
        SELECT c.conname, cl.relname, a.attname, pl.relname
        FROM pg_constraint c JOIN pg_class cl ON cl.oid=c.conrelid JOIN pg_class pl ON pl.oid=c.confrelid
        JOIN pg_attribute a ON a.attrelid=c.conrelid AND a.attnum=c.conkey[1]
        WHERE c.contype='f' AND cl.relnamespace='public'::regnamespace AND pl.relnamespace='public'::regnamespace"""):
        fks.append(tuple(row))
    funcs = {r[0] for r in psql(dsn, "SELECT proname FROM pg_proc WHERE pronamespace='public'::regnamespace")}
    has_storage = psql(dsn, "SELECT to_regclass('storage.buckets') IS NOT NULL")[0][0] == 't'
    buckets = {r[0] for r in psql(dsn, "SELECT id FROM storage.buckets")} if has_storage else set()
    checks = defaultdict(set)
    for t, d in psql(dsn, """SELECT cl.relname, pg_get_constraintdef(c.oid) FROM pg_constraint c
        JOIN pg_class cl ON cl.oid=c.conrelid WHERE c.contype='c' AND cl.relnamespace='public'::regnamespace"""):
        m = re.match(r"CHECK \(\(?\(?(\w+)\)?(?:::text)?\s*=\s*ANY\s*\(+ARRAY\[(.*)\]", d)
        if m:
            vals = set(re.findall(r"'([^']*)'", m.group(2)))
            checks[(t, m.group(1))] = vals if not checks[(t, m.group(1))] else checks[(t, m.group(1))] & vals

    missing_tables = sorted(t for t in usage['tables'] if t not in cols)
    missing_cols = defaultdict(set)
    unresolved_embeds, ambiguous = set(), set()

    def resolve(parent, rel, hint):
        """Return target table of an embed, or None."""
        if rel in cols:
            target = rel
        else:  # embed through FK column name, e.g. member:member_id(...)
            cands = [p for (cn, ch, cc, p) in fks if ch == parent and cc == rel]
            target = cands[0] if cands else None
        if target is None:
            return None
        if hint and hint not in ('inner', 'left'):
            ok = any(cn == hint or (cc == hint and {ch, p} == {parent, target}) for (cn, ch, cc, p) in fks
                     if {ch, p} == {parent, target})
            if not ok:
                unresolved_embeds.add((parent, rel, hint, 'hint not found'))
        else:
            n = sum(1 for (cn, ch, cc, p) in fks if (ch == parent and p == target) or (ch == target and p == parent))
            if n == 0:
                unresolved_embeds.add((parent, rel, hint, 'no FK relationship'))
            elif n > 1 and rel == target:
                ambiguous.add((parent, target, n))
        return target

    def table_of(t):
        if isinstance(t, str):
            return t
        _, parent, rel, hint = t
        parent = table_of(parent)
        return resolve(parent, rel, hint) if parent else None

    for e in usage['embeds']:
        parent = table_of(e['parent'])
        if parent:
            resolve(parent, e['rel'], e['hint'])
    for c in usage['columns']:
        t = table_of(c['table'])
        if t is None or t not in cols:
            continue
        if c['column'] not in cols[t]:
            missing_cols[t].add((c['column'], c['file'], c['how']))
    missing_rpc = sorted({r['fn'] for r in usage['rpc']} - funcs)
    missing_buckets = sorted({b['bucket'] for b in usage['buckets']} - buckets) if has_storage else ['(storage schema absent)']
    bad_values = set()
    for v in usage['values']:
        allowed = checks.get((v['table'], v['column']))
        if allowed and v['value'] not in allowed:
            bad_values.add((v['table'], v['column'], v['value'], v['how'], v['file']))

    n_cols = len({(str(c['table']), c['column']) for c in usage['columns']})
    print(f"code tables: {len(usage['tables'])}  distinct (table,column) refs: {n_cols}  embeds: {len(usage['embeds'])}  "
          f"rpc: {len({r['fn'] for r in usage['rpc']})}  buckets: {sorted({b['bucket'] for b in usage['buckets']})}")
    print('MISSING TABLES:', missing_tables or 'none')
    print('MISSING COLUMNS:', 'none' if not missing_cols else '')
    for t in sorted(missing_cols):
        for c in sorted(missing_cols[t]):
            print(f'  {t}.{c[0]}  ({c[2]} in {c[1]})')
    print('MISSING RPC:', missing_rpc or 'none')
    print('MISSING BUCKETS:', missing_buckets or 'none')
    print('UNRESOLVED EMBEDS:', sorted(unresolved_embeds) or 'none')
    print('AMBIGUOUS EMBEDS (no !hint, >1 FK; PostgREST returns PGRST201):', sorted(ambiguous) or 'none')
    print('LITERALS VIOLATING CHECK CONSTRAINTS:', sorted(bad_values) or 'none')
    print('DYNAMIC .from(<var>) (not statically checked):', sorted({d['file'] for d in usage['dynamic_from']}) or 'none')
    sys.exit(1 if (missing_tables or missing_cols or missing_rpc or (has_storage and missing_buckets)) else 0)


if __name__ == '__main__':
    main()
