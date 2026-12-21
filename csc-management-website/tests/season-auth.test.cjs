/* eslint-disable @typescript-eslint/no-require-imports, @next/next/no-assign-module-variable -- CommonJS node:test harness */
const test = require('node:test')
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const ts = require('typescript')
const vm = require('node:vm')
const root = path.resolve(__dirname, '..')
const password = load('lib/password.ts', {}, { window: { crypto: require('node:crypto').webcrypto }, TextEncoder })

function storage() {
    const items = new Map()
    return { getItem: k => items.get(k) ?? null, setItem: (k, v) => items.set(k, v), removeItem: k => items.delete(k) }
}
function database(rows = {}, errors = {}) {
    const calls = []
    return { calls, rows, from(table) {
        const call = { table, filters: [], operation: 'select' }; calls.push(call)
        const q = {
            select(columns) { call.columns = columns; return q },
            update(value) { call.operation = 'update'; call.value = value; return q },
            insert(value) { call.operation = 'insert'; call.value = value; return q },
            eq(k, v) { call.filters.push([k, v]); return q },
            order() { return q },
            limit() { return q },
            single() { call.single = true; return q },
            maybeSingle() { call.single = true; return q },
            then(resolve, reject) {
                const error = errors[`${table}:${call.operation}`] || errors[table] || null
                // Embedded-resource filters (e.g. season_memberships.season_id) are applied by PostgREST, not by this mock.
                let data = (rows[table] || []).filter(r => call.filters.every(([k, v]) => k.includes('.') || r[k] === v))
                if (call.operation === 'update' && !error) data.forEach(r => Object.assign(r, call.value))
                if (call.operation === 'insert') data = error ? null : call.value
                return Promise.resolve({ data: call.single ? (data || [])[0] || null : data, error }).then(resolve, reject)
            }
        }; return q
    } }
}
function load(file, mocks = {}, globals = {}) {
    const code = ts.transpileModule(fs.readFileSync(path.join(root, file), 'utf8'), {
        compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020, jsx: ts.JsxEmit.ReactJSX }
    }).outputText
    const module = { exports: {} }
    vm.runInNewContext(code, { module, exports: module.exports, require: name => name in mocks ? mocks[name] : require(name), console, ...globals }, { filename: file })
    return module.exports
}
const season = { id: 's1', name: 'Season One', cabinet_name: 'One', is_active: true }
const member = { id: 'a1', full_name: 'Account One', current_season_id: 's1', is_active: true, role: 'Staff', department: 'Business', season_memberships: [{ season_id: 's1', is_active: true }] }
const membership = { member_id: 'a1', season_id: 's1', is_active: true, role: 'Staff', department: 'Business' }
function authFixture(overrides = {}, errors = {}) {
    const db = database({ members: [{ ...member }], seasons: [{ ...season }], season_memberships: [{ ...membership }], ...overrides }, errors)
    const localStorage = storage()
    const auth = load('lib/auth.ts', { './supabase': { supabase: db } }, { localStorage, window: {} })
    return { auth, db, localStorage }
}

test('login rejects a different season even with an explicit membership there', async () => {
    const { auth, localStorage } = authFixture({ seasons: [{ id: 's2' }], season_memberships: [{ ...membership, season_id: 's2' }] })
    assert.equal(await auth.loginUser('a1', 's2'), null)
    assert.equal(localStorage.getItem('csc_current_user'), null)
})

for (const [name, overrides, errors] of [
    ['inactive account', { members: [{ ...member, is_active: false }] }],
    ['missing membership', { season_memberships: [] }],
    ['inactive membership', { season_memberships: [{ ...membership, is_active: false }] }],
    ['missing season', { seasons: [] }],
    ['season no longer active', { seasons: [{ ...season, is_active: false }] }],
    ['member query error', {}, { members: { message: 'missing column' } }],
    ['membership query error', {}, { season_memberships: { message: 'unavailable' } }],
]) {
    test(`login fails closed for ${name}`, async () => {
        const { auth, db, localStorage } = authFixture(overrides, errors)
        localStorage.setItem('csc_current_user', 'stale')
        assert.equal(await auth.loginUser('a1', 's1'), null)
        assert.equal(localStorage.getItem('csc_current_user'), null)
        assert.equal(db.calls.filter(c => c.table === 'members').length, 1)
    })
}
test('valid login uses active season membership role and persists the correct season', async () => {
    const { auth, localStorage } = authFixture({ season_memberships: [{ ...membership, role: 'Secretary' }] })
    const user = await auth.loginUser('a1', 's1')
    assert.equal(user.role, 'Secretary')
    assert.equal(user.season_id, 's1')
    assert.equal(JSON.parse(localStorage.getItem('csc_current_season')).id, 's1')
})
test('login requires an explicit chosen season', async () => {
    assert.equal(await authFixture().auth.loginUser('a1'), null)
})

// Lightweight hook host: executes real component/effect/handler functions without a DOM.
function host(file, mocks, globals = {}) {
    const state = [], effects = [], refs = [], cleanups = []
    let cursor = 0, refCursor = 0, tree
    const react = {
        useState(initial) { const i = cursor++; if (!(i in state)) state[i] = initial; return [state[i], v => { state[i] = typeof v === 'function' ? v(state[i]) : v }] },
        useRef(initial) { const i = refCursor++; return refs[i] ||= { current: initial } },
        useEffect(fn, deps) { const i = cursor++; const prev = state[i]; if (!prev || deps.some((d, j) => d !== prev[j])) { state[i] = deps; effects.push(() => { cleanups[i]?.(); cleanups[i] = fn() }) } },
    }
    const Component = load(file, { ...mocks, react }, globals).default
    return {
        render() { cursor = 0; refCursor = 0; tree = Component({ children: 'protected dashboard' }); return tree },
        async flush() { while (effects.length) effects.shift()(); for (let i = 0; i < 12; i++) await new Promise(r => setImmediate(r)) },
        nodes(type) { const found = []; function visit(n) { if (!n || typeof n !== 'object') return; if (n.type === type) found.push(n); const c = n.props?.children; (Array.isArray(c) ? c.flat(Infinity) : [c]).forEach(visit) }; visit(tree); return found },
        unmount() { cleanups.forEach(cleanup => cleanup?.()) },
        text() { return JSON.stringify(tree) },
    }
}
function providerFixture(storedUser, overrides = {}) {
    const f = authFixture(overrides)
    if (storedUser) { f.localStorage.setItem('csc_current_user', JSON.stringify(storedUser)); f.localStorage.setItem('csc_current_season', JSON.stringify(season)) }
    const navigations = []
    const router = { push: p => navigations.push(p), replace: p => navigations.push(p), refresh() {} }
    const window = { location: { assign: p => navigations.push(p) } }
    const h = host('components/AuthProvider.tsx', { '@/lib/auth': f.auth, 'next/navigation': { usePathname: () => '/dashboard', useRouter: () => router } }, { localStorage: f.localStorage, window })
    return { ...f, h, navigations }
}
test('stored account is revalidated and inactive restored sessions are discarded', async () => {
    const { h, localStorage } = providerFixture({ id: 'a1', season_id: 's1' }, { members: [{ ...member, is_active: false }] })
    h.render(); await h.flush(); const tree = h.render()
    assert.equal(tree.props.value.currentUser, null)
    assert.equal(localStorage.getItem('csc_current_user'), null)
})
test('season is always the active one: stored season and other-season sessions are rejected with a notice', async () => {
    const s2 = { id: 's2', name: 'Two', cabinet_name: 'Dormant', is_active: false }
    const f = providerFixture(null, { seasons: [season, s2], members: [{ ...member, current_season_id: 's2', season_memberships: [{ season_id: 's2', is_active: true }] }] })
    f.localStorage.setItem('csc_current_user', JSON.stringify({ id: 'a1', season_id: 's2' }))
    f.localStorage.setItem('csc_current_season', JSON.stringify(s2))
    f.h.render(); await f.h.flush(); const value = f.h.render().props.value
    assert.equal(value.currentSeason.id, 's1')
    assert.equal(value.currentUser, null)
    assert.equal(value.sessionNotice, f.auth.SESSION_ENDED)
    assert.equal(f.localStorage.getItem('csc_current_user'), null)
    assert.equal(value.switchSeason, undefined)
})
test('a valid stored session in the active season is kept after reload', async () => {
    const f = providerFixture({ id: 'a1', season_id: 's1' })
    f.h.render(); await f.h.flush(); const value = f.h.render().props.value
    assert.equal(value.currentUser.id, 'a1')
    assert.equal(value.currentSeason.id, 's1')
    assert.equal(value.sessionNotice, null)
})
for (const [name, seasons, message] of [
    ['no active season', [{ ...season, is_active: false }], 'NO_ACTIVE_SEASON'],
    ['two active seasons', [season, { id: 's2', is_active: true }], 'MULTIPLE_ACTIVE_SEASONS'],
]) {
    test(`provider fails closed with ${name}`, async () => {
        const f = providerFixture({ id: 'a1', season_id: 's1' }, { seasons })
        f.h.render(); await f.h.flush(); const value = f.h.render().props.value
        assert.equal(value.currentSeason, null)
        assert.equal(value.currentUser, null)
        assert.equal(value.seasonError, f.auth[message])
        assert.match(value.seasonError, /Kelola Season/)
        assert.equal(f.localStorage.getItem('csc_current_user'), null)
    })
}
test('login fails when the season is deactivated mid-flow (stale login page)', async () => {
    const f = providerFixture(null)
    f.h.render(); await f.h.flush(); const context = f.h.render().props.value
    f.db.rows.seasons[0].is_active = false
    await assert.rejects(context.login('a1', 's1'), /periode aktif/)
    assert.equal(f.h.render().props.value.currentUser, null)
    assert.equal(f.localStorage.getItem('csc_current_user'), null)
})
test('login for a season other than the active one is refused before any query', async () => {
    const f = providerFixture(null, { seasons: [season, { id: 's2', is_active: false }] })
    f.h.render(); await f.h.flush(); const context = f.h.render().props.value
    const before = f.db.calls.length
    await assert.rejects(context.login('a1', 's2'), /Periode aktif telah berubah/)
    assert.equal(f.db.calls.length, before)
})
function pageFixture(rows = {}, errors = {}, passwordImpl = password, contextOverrides = {}) {
    const f = authFixture(rows, errors), logins = []
    const context = { login: async (...args) => { logins.push(args) }, currentSeason: season, seasonError: null, sessionNotice: null, ...contextOverrides }
    const h = host('app/login/page.tsx', { '@/lib/auth': { ...f.auth, useCurrentUser: () => context }, '@/lib/supabase': { supabase: f.db }, '@/lib/password': passwordImpl })
    return { ...f, h, logins, context, async ready() { for (let i = 0; i < 4; i++) { h.render(); await h.flush() }; h.render() } }
}
test('account list shows only active-season accounts with an active membership in that season', async () => {
    const f = pageFixture({ members: [
        { ...member },
        { ...member, id: 'a2', current_season_id: 's2', season_memberships: [{ season_id: 's2', is_active: true }] },
        { ...member, id: 'a3', is_active: false },
        { ...member, id: 'a4', season_memberships: [{ season_id: 's1', is_active: false }] },
        { ...member, id: 'a5', season_memberships: [] },
    ] })
    await f.ready()
    assert.deepEqual(f.h.nodes('option').map(n => n.props.value).filter(v => v?.startsWith('a')), ['a1'])
    const q = f.db.calls.find(c => c.table === 'members')
    assert.match(q.columns, /season_memberships!inner/)
    for (const filter of [['current_season_id', 's1'], ['is_active', true], ['season_memberships.season_id', 's1'], ['season_memberships.is_active', true]]) {
        assert.ok(q.filters.some(([k, v]) => k === filter[0] && v === filter[1]), filter.join('='))
    }
})
test('login page has no season selector, only a read-only active season label', async () => {
    const f = pageFixture(); await f.ready()
    assert.equal(f.h.nodes('select').length, 1)
    assert.equal(f.h.nodes('option').some(n => n.props.value === 's1' || n.props.value === 's2'), false)
    const label = f.h.nodes('div').find(n => n.props['data-testid'] === 'active-season-label')
    assert.equal(Array.from(label.props.children[1].props.children).join(''), 'One · Season One')
})
for (const message of ['NO_ACTIVE_SEASON', 'MULTIPLE_ACTIVE_SEASONS']) {
    test(`login page fails closed (${message}) without loading accounts`, async () => {
        const auth = authFixture().auth
        const f = pageFixture({}, {}, password, { currentSeason: null, seasonError: auth[message] })
        await f.ready()
        assert.equal(f.db.calls.filter(c => c.table === 'members').length, 0)
        assert.equal(f.h.nodes('select').length, 0)
        assert.ok(f.h.text().includes(auth[message]))
    })
}
test('schema failure never falls back to basic account rows or passwordless login', async () => {
    const f = pageFixture({}, { members: { message: 'password column missing' } }); await f.ready()
    assert.equal(f.db.calls.filter(c => c.table === 'members').length, 1)
    assert.equal(f.h.nodes('option').some(n => n.props.value === 'a1'), false)
    assert.equal(f.logins.length, 0)
    assert.match(f.h.text(), /Gagal/)
    assert.equal(f.h.nodes('select').length, 0) // no account list and no season selector
})
async function enterSetup(f) {
    await f.ready()
    f.h.nodes('select')[0].props.onChange({ target: { value: 'a1' } }); f.h.render()
    await f.h.nodes('button').find(n => n.props.children === 'Lanjutkan').props.onClick(); f.h.render()
    f.h.nodes('input').find(n => n.props.placeholder === 'Min. 6 karakter').props.onChange({ target: { value: 'secret1' } })
    f.h.nodes('input').find(n => n.props.placeholder === 'Ulangi password').props.onChange({ target: { value: 'secret1' } }); f.h.render()
}
for (const failure of ['error', 'zero rows']) {
    test(`password setup aborts login on update ${failure}`, async () => {
        const f = pageFixture({ members: [{ ...member, has_set_password: false, password_hash: null }] })
        await enterSetup(f)
        if (failure === 'error') {
            const original = f.db.from.bind(f.db)
            f.db.from = table => { const q = original(table); q.update = () => { q.then = resolve => Promise.resolve({ data: null, error: { message: 'save denied' } }).then(resolve); return q }; return q }
        } else {
            // Account moved to a different season after the list loaded.
            const original = f.db.from.bind(f.db)
            f.db.from = table => { const q = original(table); const update = q.update; q.update = v => { update(v); q.eq('id', 'not-found'); return q }; return q }
        }
        await f.h.nodes('button').find(n => n.props.children === '✅ Simpan Password & Masuk').props.onClick()
        f.h.render()
        assert.equal(f.logins.length, 0)
        assert.match(f.h.text(), /Gagal/)
        assert.equal(f.h.nodes('button').find(n => n.props.children === '✅ Simpan Password & Masuk').props.disabled, false)
    })
}
test('successful password setup updates only the active selected-season account and logs into that season', async () => {
    const f = pageFixture({ members: [{ ...member, has_set_password: false, password_hash: null }] })
    await enterSetup(f)
    await f.h.nodes('button').find(n => n.props.children === '✅ Simpan Password & Masuk').props.onClick()
    assert.deepEqual(f.logins.map(x => Array.from(x)), [['a1', 's1']])
    const update = f.db.calls.find(c => c.operation === 'update')
    assert.ok(update.filters.some(([k, v]) => k === 'current_season_id' && v === 's1'))
    assert.ok(update.filters.some(([k, v]) => k === 'is_active' && v === true))
    assert.ok(update.filters.some(([k, v]) => k === 'has_set_password' && v === false))
})
test('password setup aborts when the active season changed after the list loaded', async () => {
    const f = pageFixture({ members: [{ ...member, has_set_password: false, password_hash: null }] })
    await enterSetup(f)
    f.db.rows.seasons[0].is_active = false
    await f.h.nodes('button').find(n => n.props.children === '✅ Simpan Password & Masuk').props.onClick()
    f.h.render()
    assert.equal(f.db.calls.some(c => c.operation === 'update'), false)
    assert.equal(f.logins.length, 0)
    assert.match(f.h.text(), /Periode aktif telah berubah/)
})

function deferred() {
    let resolve
    const promise = new Promise(r => { resolve = r })
    return { promise, resolve }
}
test('unmounted password setup does not write or login after hashing finishes', async () => {
    const gate = deferred()
    const f = pageFixture({ members: [{ ...member, has_set_password: false, password_hash: null }] }, {}, { ...password, hashPassword: () => gate.promise })
    await enterSetup(f)
    const pending = f.h.nodes('button').find(n => n.props.children === '✅ Simpan Password & Masuk').props.onClick()
    f.h.unmount()
    gate.resolve('hash')
    await pending
    assert.equal(f.db.calls.some(c => c.operation === 'update'), false)
    assert.equal(f.logins.length, 0)
})
for (const mode of ['setup', 'password']) {
    test(`${mode} keeps account and season locked throughout async authentication`, async () => {
        const gate = deferred()
        const f = pageFixture({ members: [{ ...member, has_set_password: mode !== 'setup', password_hash: mode === 'setup' ? null : 'hash' }] }, {}, {
            hashPassword: () => gate.promise,
            verifyPassword: () => gate.promise,
        })
        if (mode === 'setup') await enterSetup(f)
        else {
            await f.ready()
            f.h.nodes('select')[0].props.onChange({ target: { value: 'a1' } }); f.h.render()
            await f.h.nodes('button').find(n => n.props.children === 'Lanjutkan').props.onClick(); f.h.render()
            f.h.nodes('input')[0].props.onChange({ target: { value: 'secret1' } }); f.h.render()
        }
        const loginGate = deferred()
        f.context.login = async (...args) => { f.logins.push(args); await loginGate.promise }
        f.h.render()
        const submit = f.h.nodes('button').find(n => n.props.children === (mode === 'setup' ? '✅ Simpan Password & Masuk' : '🔐 Masuk'))
        const pending = submit.props.onClick()
        // Repeated Enter/click events must not start a second operation.
        await submit.props.onClick()
        f.h.render()
        const change = f.h.nodes('button').find(n => /^Ganti/.test(n.props.children))
        assert.equal(change.props.disabled, true)
        change.props.onClick() // Handler also guards stale/programmatic events.
        f.h.render()
        assert.equal(f.h.nodes('select').length, 0)
        gate.resolve(mode === 'setup' ? 'hashed' : true)
        await f.h.flush(); f.h.render()
        assert.equal(f.h.nodes('button').find(n => /^Ganti/.test(n.props.children)).props.disabled, true)
        assert.equal(f.logins.length, 1)
        loginGate.resolve()
        await pending
        assert.deepEqual(f.logins.map(x => Array.from(x)), [['a1', 's1']])
    })
}

function membersPage(errors = {}) {
    const db = database({ members: [{ ...member }, { ...member, id: 'old', current_season_id: 's2' }] }, errors)
    const icon = new Proxy({}, { get: () => () => null })
    const h = host('app/(dashboard)/members/page.tsx', {
        '@/lib/supabase': { supabase: db },
        '@/lib/auth': { useCurrentUser: () => ({ currentUser: { id: 'a1', role: 'BOE', department: 'Executive' }, currentSeason: season }) },
        '@/lib/rbac': { canPerformAction: () => true },
        '@/lib/utils': { getInitials: String },
        '@/lib/password': {},
        '@/lib/export': {},
        'lucide-react': icon,
        '@/components/CsvImportModal': () => null,
        '@/components/DeleteMemberModal': () => null,
    }, { alert() {}, confirm: () => true })
    return { db, h, async ready() { for (let i = 0; i < 3; i++) { h.render(); await h.flush() }; h.render() } }
}
async function submitNewMember(p) {
    p.h.nodes('button').find(n => JSON.stringify(n.props.children).includes('Tambah Anggota')).props.onClick(); p.h.render()
    await p.h.nodes('form')[0].props.onSubmit({ preventDefault() {} })
    await p.ready()
}
test('members page lists the current season and new members are inserted into it', async () => {
    const p = membersPage(); await p.ready()
    const list = p.db.calls.find(c => c.table === 'members' && c.operation === 'select')
    assert.ok(list.filters.some(([k, v]) => k === 'current_season_id' && v === 's1'))
    assert.match(p.h.text(), /"Anggota CSC \(",1,"\)"/)
    await submitNewMember(p)
    const insert = p.db.calls.find(c => c.operation === 'insert')
    assert.equal(insert.value.current_season_id, 's1')
    assert.equal(insert.value.season_id, 's1')
})
test('members page surfaces insert and list errors instead of failing silently', async () => {
    const p = membersPage({ 'members:insert': { message: 'permission denied' } }); await p.ready()
    await submitNewMember(p)
    assert.match(p.h.text(), /Gagal menyimpan anggota: permission denied/)
    assert.equal(p.h.nodes('form').length, 1) // modal stays open
    const q = membersPage({ 'members:select': { message: 'boom' } }); await q.ready()
    assert.match(q.h.text(), /Gagal memuat data anggota: boom/)
})
