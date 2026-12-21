/* eslint-disable @typescript-eslint/no-require-imports -- CommonJS node:test harness */
const test = require('node:test')
const assert = require('node:assert/strict')
const fs = require('node:fs')
const vm = require('node:vm')
const ts = require('typescript')
const path = require('node:path')
const root = path.resolve(__dirname, '..')
const read = file => fs.readFileSync(path.join(root, file), 'utf8')
function load(file) {
  const exports = {}
  vm.runInNewContext(ts.transpileModule(read(file), {compilerOptions: {module: ts.ModuleKind.CommonJS}}).outputText, {exports, Date})
  return exports
}
const dash = load('lib/dashboard.ts')
const plain = value => JSON.parse(JSON.stringify(value))

test('dashboard has no hardcoded KPI dummy series or fake trend badge', () => {
  const src = read('app/(dashboard)/dashboard/page.tsx')
  assert.doesNotMatch(src, /Tren KPI Organisasi|\+8\.2%|target:\s*\d+\s*,\s*actual:\s*\d+|AreaChart/)
  assert.match(src, /from\('program_kpis'\)[^\n]*\.eq\('season_id', seasonId\)/)
  assert.match(src, /Belum ada KPI di periode ini/)
})

test('finance chart builds a fixed Jan–Des series for the season year only', () => {
  const rows = plain(dash.buildFinanceYear([
    {amount: 100, type: 'income', transaction_date: '2027-01-15'},
    {amount: '50', type: 'expense', transaction_date: '2027-12-31'},
    {amount: 999, type: 'income', transaction_date: '2026-01-15'},
    {amount: 7, type: 'income', transaction_date: null},
  ], 2027))
  assert.deepEqual(rows.map(r => r.name), ['Jan', 'Feb', 'Mar', 'Apr', 'Mei', 'Jun', 'Jul', 'Agu', 'Sep', 'Okt', 'Nov', 'Des'])
  assert.deepEqual(rows[0], {name: 'Jan', income: 100, expense: 0})
  assert.deepEqual(rows[11], {name: 'Des', income: 0, expense: 50})
  assert.equal(rows.reduce((s, r) => s + r.income + r.expense, 0), 150)
  assert.equal(plain(dash.buildFinanceYear([], 2027)).length, 12)
})

test('season operating year is year_end with a current-year fallback', () => {
  assert.deepEqual(plain(dash.seasonOperatingYear({year_end: 2027})), {year: 2027, fallback: false})
  assert.deepEqual(plain(dash.seasonOperatingYear({year_end: 2026})), {year: 2026, fallback: false})
  assert.deepEqual(plain(dash.seasonOperatingYear(null, new Date('2030-05-01'))), {year: 2030, fallback: true})
})

test('KPI achievement is the weighted, capped average and empty when no KPI', () => {
  assert.deepEqual(plain(dash.summarizeKpis([])), {overall: null, perProgram: []})
  const s = plain(dash.summarizeKpis([
    {target_value: 100, current_value: 50, weight: 1, program: {name: 'A'}},
    {target_value: 10, current_value: 20, weight: 3, program: {name: 'B'}},
    {target_value: 0, current_value: 5, weight: 1, program: {name: 'C'}},
  ]))
  assert.equal(s.overall, 87.5)
  assert.deepEqual(s.perProgram, [{name: 'A', capaian: 50}, {name: 'B', capaian: 100}])
})

// Static guard: every read of a season-owned table inside the dashboard area carries a season filter.
const SEASON_TABLES = ['admin_evaluations', 'admin_notifications', 'admin_reviews', 'admin_revision_logs', 'advocacy_aspirations', 'agent_applications',
  'attendance_session_members', 'attendance_sessions', 'broadcast_schedules', 'business_partners', 'content_plans', 'content_requests', 'counseling_requests',
  'documents', 'editorial_plans', 'event_attendees', 'events', 'external_orders', 'financial_transactions', 'guest_invitation_pics', 'guest_invitations',
  'incoming_mails', 'logbook_entries', 'media_partners', 'member_kas', 'members', 'operating_directory', 'partner_offers', 'partner_services',
  'performance_rankings', 'pr_jobdesk', 'pr_requests', 'program_evaluations', 'program_kpis', 'program_partners', 'programs', 'reimbursement_attachments',
  'reimbursements', 'sop_chatbot_logs', 'sop_guides', 'timeline_entries']
// file:table reads that are intentionally not season-filtered (with reason).
const ALLOWLIST = {
  'app/(dashboard)/boe/seasons/page.tsx': 'Kelola Season manages every season by design',
  'components/layout/Sidebar.tsx:members': "own account row by id (password change)",
}
function files(dir) {
  return fs.readdirSync(path.join(root, dir), {withFileTypes: true}).flatMap(e => e.isDirectory() ? files(path.join(dir, e.name)) : /\.tsx?$/.test(e.name) ? [path.join(dir, e.name)] : [])
}
test('every dashboard read of a season table is season-scoped', () => {
  const offenders = []
  for (const file of [...files('app/(dashboard)'), 'components/layout/Sidebar.tsx', 'components/SopChatbot.tsx']) {
    if (ALLOWLIST[file]) continue
    const src = read(file)
    for (const m of src.matchAll(/\.from\(\s*'(\w+)'\s*\)\s*\.select\(/g)) {
      if (!SEASON_TABLES.includes(m[1]) || ALLOWLIST[`${file}:${m[1]}`]) continue
      let i = m.index + m[0].length, depth = 1
      while (depth && i < src.length) { if (src[i] === '(') depth++; else if (src[i] === ')') depth--; i++ }
      // The rest of the builder chain: same line plus continuation lines starting with '.'
      const chain = src.slice(i).split('\n').filter((line, n, all) => n === 0 || all.slice(1, n + 1).every(l => /^\s*\./.test(l))).join('\n').split('.from(')[0]
      if (!/season_id/.test(chain)) offenders.push(`${file}:${src.slice(0, m.index).split('\n').length} ${m[1]}`)
    }
  }
  assert.deepEqual(offenders, [])
})
