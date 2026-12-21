#!/usr/bin/env python3
"""Extract Supabase usage (tables, columns, embeds, rpc, storage buckets) from app code.

Usage: python3 supabase/test/extract_code_usage.py > usage.json
Run from csc-management-website/. Heuristic static parser for supabase-js query chains.
"""
import json
import os
import re
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..', '..'))
SCAN_DIRS = ['app', 'components', 'lib']
FILTER_METHODS = {'eq', 'neq', 'gt', 'gte', 'lt', 'lte', 'like', 'ilike', 'is', 'in',
                  'contains', 'containedBy', 'order', 'not', 'filter', 'match',
                  'textSearch', 'overlaps', 'rangeGt', 'rangeLt'}
WRITE_METHODS = {'insert', 'update', 'upsert'}


def read_balanced(s, i):
    """s[i] == '(' ; return (content, index_after_close)."""
    assert s[i] == '('
    depth = 0
    j = i
    n = len(s)
    while j < n:
        c = s[j]
        if c in '\'"`':
            q = c
            j += 1
            while j < n and s[j] != q:
                if s[j] == '\\':
                    j += 1
                elif q == '`' and s[j] == '$' and j + 1 < n and s[j + 1] == '{':
                    # skip template expression
                    d = 0
                    while j < n:
                        if s[j] == '{':
                            d += 1
                        elif s[j] == '}':
                            d -= 1
                            if d == 0:
                                break
                        j += 1
                j += 1
        elif c in '([{':
            depth += 1
        elif c in ')]}':
            depth -= 1
            if depth == 0:
                return s[i + 1:j], j + 1
        elif c == '/' and j + 1 < n and s[j + 1] == '/':
            while j < n and s[j] != '\n':
                j += 1
            continue
        j += 1
    return s[i + 1:], n


def skip_ws(s, i):
    n = len(s)
    while i < n:
        if s[i].isspace():
            i += 1
        elif s.startswith('//', i):
            while i < n and s[i] != '\n':
                i += 1
        elif s.startswith('/*', i):
            k = s.find('*/', i)
            i = n if k < 0 else k + 2
        else:
            break
    return i


def parse_chain(s, i):
    calls = []
    n = len(s)
    while True:
        j = skip_ws(s, i)
        if j < n and s[j] == '?' and j + 1 < n and s[j + 1] == '.':
            j += 1
        if j >= n or s[j] != '.':
            break
        m = re.match(r'\.([A-Za-z_]\w*)', s[j:])
        if not m:
            break
        name = m.group(1)
        k = skip_ws(s, j + m.end())
        if k < n and s[k] == '(':
            args, k2 = read_balanced(s, k)
            calls.append((name, args))
            i = k2
        else:
            calls.append((name, None))
            i = k
    return calls


def first_string(args):
    m = re.match(r"\s*(['\"`])((?:(?!\1).)*)\1", args or '', re.S)
    return m.group(2) if m else None


def split_top(s, sep=','):
    out, depth, cur = [], 0, ''
    for c in s:
        if c in '([{':
            depth += 1
        elif c in ')]}':
            depth -= 1
        if c == sep and depth == 0:
            out.append(cur)
            cur = ''
        else:
            cur += c
    if cur.strip():
        out.append(cur)
    return out


def parse_select(sel, table, usage, file):
    sel = re.sub(r'\s+', '', sel)
    for item in split_top(sel):
        if not item or item == '*':
            continue
        m = re.match(r'^(?:([\w]+):)?([\w]+)(?:!([\w]+))?(?:!inner|!left)?\((.*)\)$', item, re.S)
        if m:
            alias, rel, hint, inner = m.groups()
            usage['embeds'].append({'parent': table, 'rel': rel, 'hint': hint, 'file': file})
            parse_select(inner, ('?rel', table, rel, hint), usage, file)
            continue
        col = item.split('::')[0]
        if ':' in col:
            col = col.split(':', 1)[1]
        if '->' in col:
            col = col.split('->')[0]
        add_col(usage, table, col, file, 'select')


def add_col(usage, table, col, file, how):
    if not col or col == '*' or not re.match(r'^\w+$', col):
        return
    usage['columns'].append({'table': table, 'column': col, 'file': file, 'how': how})


def object_keys(obj_src):
    """Return top-level keys of a JS object literal source (without braces)."""
    keys = []
    for part in split_top(obj_src):
        p = part.strip()
        if not p or p.startswith('...'):
            continue
        m = re.match(r"^(['\"]?)([A-Za-z_]\w*)\1\s*:", p)
        if m:
            keys.append(m.group(2))
        elif re.match(r'^[A-Za-z_]\w*$', p):
            keys.append(p)  # shorthand
    return keys


def ident_object_keys(ident, src_text, depth=0):
    """Keys of object literal assigned to `ident` (const/let/var, or useState initial value)."""
    keys = []
    pats = [r'(?:const|let|var)\s+' + re.escape(ident) + r'\b[^=\n]*=\s*\{',
            r'const\s*\[\s*' + re.escape(ident) + r'\s*,[^\]]*\]\s*=\s*useState(?:<[^>]*>)?\(\s*\{']
    for pat in pats:
        for m in re.finditer(pat, src_text):
            k = m.end() - 1
            d = 0
            for idx in range(k, len(src_text)):
                ch = src_text[idx]
                if ch == '{':
                    d += 1
                elif ch == '}':
                    d -= 1
                    if d == 0:
                        body = src_text[k + 1:idx]
                        keys += object_keys(body)
                        if depth < 2:
                            for sp in re.finditer(r'\.\.\.([A-Za-z_]\w*)', body):
                                keys += ident_object_keys(sp.group(1), src_text, depth + 1)
                        break
    for m in re.finditer(re.escape(ident) + r'\.([A-Za-z_]\w*)\s*=(?!=)', src_text):
        keys.append(m.group(1))
    return keys


def payload_keys(args, src_text):
    a0 = (args or '').strip()
    first0 = split_top(a0)[0].strip() if a0 else ''
    if first0.startswith('['):
        first0 = first0[1:].strip()
    if first0.startswith('{'):
        body = first0[1:first0.rfind('}')]
        ks = object_keys(body)
        for sp in re.finditer(r'\.\.\.([A-Za-z_]\w*)', body):
            ks += ident_object_keys(sp.group(1), src_text)
        return ks
    if re.match(r'^[A-Za-z_]\w*$', first0):
        return ident_object_keys(first0, src_text)
    return []


def _old_payload_keys(args, src_text):
    a = (args or '').strip()
    a = a.split('{ onConflict')[0] if a.startswith('[') else a
    first = split_top(a)[0].strip() if a else ''
    keys = []
    if first.startswith('['):
        first = first[1:].strip()
    if first.startswith('{'):
        inner, _ = read_balanced('(' + first[1:], 0) if False else (first[1:first.rfind('}')], 0)
        keys += object_keys(inner)
    elif re.match(r'^[A-Za-z_]\w*$', first):
        # find `const|let|var first = {` or `first: Type = {` in the same file
        for m in re.finditer(r'(?:const|let|var)\s+' + re.escape(first) + r'\b[^=\n]*=\s*\{', src_text):
            k = m.end() - 1
            inner, _ = read_balanced('(' + src_text[k + 1:], 0)
            # read_balanced on '(' + rest stops at the matching ')' which won't exist; use brace matcher
            depth = 0
            for idx in range(k, len(src_text)):
                ch = src_text[idx]
                if ch == '{':
                    depth += 1
                elif ch == '}':
                    depth -= 1
                    if depth == 0:
                        keys += object_keys(src_text[k + 1:idx])
                        break
        for m in re.finditer(re.escape(first) + r'\.([A-Za-z_]\w*)\s*=(?!=)', src_text):
            keys.append(m.group(1))
    return keys


def main():
    usage = {'tables': {}, 'columns': [], 'embeds': [], 'rpc': [], 'buckets': [], 'dynamic_from': [], 'values': []}
    for d in SCAN_DIRS:
        for dp, _, fns in os.walk(os.path.join(ROOT, d)):
            for fn in fns:
                if not fn.endswith(('.ts', '.tsx')):
                    continue
                path = os.path.join(dp, fn)
                rel = os.path.relpath(path, ROOT)
                src = open(path, encoding='utf-8').read()
                for m in re.finditer(r'\.rpc\(\s*[\'"`](\w+)', src):
                    usage['rpc'].append({'fn': m.group(1), 'file': rel})
                for m in re.finditer(r'storage\s*\.from\(\s*[\'"`]([\w-]+)', src):
                    usage['buckets'].append({'bucket': m.group(1), 'file': rel})
                for m in re.finditer(r'\.from\(\s*([\'"`])(\w+)\1\s*\)', src):
                    pre = src[max(0, m.start() - 40):m.start()]
                    if re.search(r'storage\s*$', pre):
                        continue
                    table = m.group(2)
                    usage['tables'].setdefault(table, []).append(rel)
                    for name, args in parse_chain(src, m.end()):
                        if name == 'select' and args is not None:
                            s = first_string(args)
                            if s is not None:
                                parse_select(s, table, usage, rel)
                        elif name in FILTER_METHODS:
                            c = first_string(args)
                            if c and name in ('eq', 'neq'):
                                vm = re.match(r"\s*['\"`][^'\"`]*['\"`]\s*,\s*'([^'\n]*)'\s*$", args or '')
                                if vm and '.' not in c:
                                    usage['values'].append({'table': table, 'column': c, 'value': vm.group(1), 'file': rel, 'how': name})
                            if c:
                                if name == 'match':
                                    continue
                                if '.' in c:  # foreign-table filter rel.col
                                    continue
                                add_col(usage, table, c, rel, name)
                            if name == 'match' and args and args.strip().startswith('{'):
                                for k in object_keys(args.strip()[1:-1]):
                                    add_col(usage, table, k, rel, 'match')
                        elif name == 'or':
                            s = first_string(args) or ''
                            for cm in re.finditer(r'(?:^|,|\()(\w+)\.(?:eq|neq|gt|gte|lt|lte|like|ilike|is|in|cs|cd)\.', s):
                                add_col(usage, table, cm.group(1), rel, 'or')
                        elif name in WRITE_METHODS:
                            for vm in re.finditer(r"(?:^|[,{\s])(\w+)\s*:\s*'([^'\n]*)'", args or ''):
                                usage['values'].append({'table': table, 'column': vm.group(1), 'value': vm.group(2), 'file': rel, 'how': name})
                            for k in payload_keys(args, src):
                                add_col(usage, table, k, rel, name)
                            oc = re.search(r'onConflict\s*:\s*[\'"`]([\w, ]+)', args or '')
                            if oc:
                                for c in oc.group(1).split(','):
                                    add_col(usage, table, c.strip(), rel, 'onConflict')
                for m in re.finditer(r'\.from\(\s*([A-Za-z_]\w*)\s*\)', src):
                    usage['dynamic_from'].append({'expr': m.group(1), 'file': rel})
    json.dump(usage, sys.stdout, indent=1, default=str)


if __name__ == '__main__':
    main()
