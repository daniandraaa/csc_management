/* eslint-disable @typescript-eslint/no-require-imports -- CommonJS node:test harness */
const test = require('node:test')
const assert = require('node:assert/strict')
const fs = require('node:fs')
const vm = require('node:vm')
const ts = require('typescript')
const path = require('node:path')
const root = path.resolve(__dirname, '..')
const season = '12345678-1234-4234-8234-123456789abc'
function load(file, dependencies) {
  const exports = {}
  vm.runInNewContext(ts.transpileModule(fs.readFileSync(path.join(root, file), 'utf8'), {compilerOptions: {module: ts.ModuleKind.CommonJS, jsx: ts.JsxEmit.ReactJSX}}).outputText,
    {exports, require: name => { if (name in dependencies) return dependencies[name]; throw Error(name) }, process: {env: {}}, console, Date})
  return exports
}
function database(errorTable, rows = {}) {
  const calls = []
  return {calls, from(table) {
    const call = {table, filters: [], select: ''}; calls.push(call)
    const builder = {
      select(columns) {call.select = columns; return this},
      eq(...args) {call.filters.push(args); return this},
      order() {return this}, limit() {return this},
      then(resolve, reject) {return Promise.resolve({data: rows[table] || [], count: 0, error: table === errorTable ? {code: '42703', message: 'column season_id does not exist'} : null}).then(resolve, reject)}
    }; return builder
  }}
}
function helpers(db) {return load('lib/supabase.ts', {'@supabase/supabase-js': {createClient: () => db}})}
const helperCalls = h => [
  value => h.getSeasonLogbookEntries(null, value), value => h.getSeasonPrograms(value),
  value => h.getSeasonEvents(value), value => h.getSeasonTransactions(value),
  value => h.getSeasonReimbursements(value), value => h.getSeasonAdvocacy(value),
  value => h.getSeasonContentRequests(value)
]
test('every season helper rejects invalid scope before constructing requests', async () => {
  const db = database(), h = helpers(db)
  for (const call of helperCalls(h)) for (const invalid of [null, undefined, '', ' ', 'all', 'bad-id', ` ${season}`]) {
    await assert.rejects(async () => call(invalid), /season|musim/i)
  }
  assert.equal(db.calls.length, 0)
})
test('every season helper attaches the exact validated season', async () => {
  const db = database(), h = helpers(db)
  for (const call of helperCalls(h)) await call(season)
  for (const call of db.calls) assert.ok(call.filters.some(([column, value]) => column === 'season_id' && value === season))
})
function dashboard(db, user) {
  const values = [], effects = []; let index = 0
  const react = {useState(initial) { const i = index++; if (!(i in values)) values[i] = initial; return [values[i], v => {values[i] = v}] }, useEffect(fn) {effects.push(fn)}}
  const jsx = (type, props) => ({type, props})
  const component = load('app/(dashboard)/dashboard/page.tsx', {
    react, 'react/jsx-runtime': {jsx, jsxs: jsx}, '@/lib/supabase': helpers(db),
    '@/lib/auth': {useCurrentUser: () => ({currentUser: user, currentSeason: {id: user.season_id, year_end: 2027}})},
    '@/lib/dashboard': load('lib/dashboard.ts', {}),
    '@/lib/utils': {formatCurrency: String, formatDateShort: String, getInitials: String},
    'lucide-react': {}, recharts: {}
  }).default
  let cleanup
  return {values, switchUser(next) {user = next}, render() {index = 0; return component()}, async run() {if (cleanup) cleanup(); this.render(); cleanup = effects.at(-1)(); for (let i = 0; i < 80; i++) await new Promise(resolve => setImmediate(resolve)); return this.render()}}
}
test('dashboard sends no requests without a valid account season', async () => {
  for (const season_id of [null, '', 'bad-id']) {
    const db = database(); await dashboard(db, {id: 'member', season_id}).run(); assert.equal(db.calls.length, 0)
  }
})
test('dashboard scopes every query including references and session attendance', async () => {
  const db = database(); await dashboard(db, {id: 'member', season_id: season}).run()
  assert.ok(db.calls.length > 10)
  for (const call of db.calls) {
    const column = call.table === 'members' ? 'current_season_id' : call.table === 'attendance_session_members' ? 'session.season_id' : 'season_id'
    assert.ok(call.filters.some(([key, value]) => key === column && value === season), `unscoped ${call.table}`)
    if (call.table === 'attendance_session_members') assert.match(call.select, /session:attendance_sessions!inner/)
  }
})
test('attendance resets when the next season has no records', async () => {
  const rows = {attendance_session_members: [{status: 'present'}]}
  const db = database(null, rows), page = dashboard(db, {id: 'member', season_id: season})
  await page.run()
  assert.equal(page.values[3].total, 1)
  page.switchUser({id: 'member-2', season_id: 'abcdefab-1234-4234-8234-123456789abc'})
  assert.ok(!JSON.stringify(page.render()).includes('stats-grid'))
  rows.attendance_session_members = []
  await page.run()
  assert.equal(page.values[3].total, 0)
})
test('dashboard reports missing migration instead of rendering partial or global data', async () => {
  const db = database('documents'); const view = await dashboard(db, {id: 'member', season_id: season}).run()
  assert.match(JSON.stringify(view), /migrasi|migration/i)
  assert.ok(!JSON.stringify(view).includes('stats-grid'))
  assert.ok(db.calls.filter(c => c.table === 'documents').every(c => c.filters.some(([key]) => key === 'season_id')))
})
