/** Indonesian short month labels, January–December. */
export const MONTHS_ID = ['Jan', 'Feb', 'Mar', 'Apr', 'Mei', 'Jun', 'Jul', 'Agu', 'Sep', 'Okt', 'Nov', 'Des']

type Txn = { amount: number | string | null; type: string | null; transaction_date: string | null }

/** Fixed 12-month (Jan–Des) income/expense series for one calendar year. */
export function buildFinanceYear(txns: Txn[] | null | undefined, year: number) {
    const rows = MONTHS_ID.map(name => ({ name, income: 0, expense: 0 }))
    for (const t of txns || []) {
        const date = t.transaction_date || ''
        if (Number(date.slice(0, 4)) !== year) continue
        const month = Number(date.slice(5, 7)) - 1
        if (!(month >= 0 && month < 12)) continue
        const amount = Number(t.amount) || 0
        if (t.type === 'income') rows[month].income += amount
        else if (t.type === 'expense') rows[month].expense += amount
    }
    return rows
}

/** Operating year of a season = year_end; falls back to the current calendar year. */
export function seasonOperatingYear(season: { year_end?: number | null } | null | undefined, now = new Date()) {
    const year = Number(season?.year_end)
    return Number.isInteger(year) && year > 0 ? { year, fallback: false } : { year: now.getFullYear(), fallback: true }
}

type Kpi = { target_value: number | string | null; current_value: number | string | null; weight?: number | string | null; program?: { name?: string | null } | { name?: string | null }[] | null }

function ratio(k: Kpi) {
    const target = Number(k.target_value) || 0
    if (target <= 0) return null
    return Math.min(Math.max((Number(k.current_value) || 0) / target, 0), 1)
}

/**
 * KPI achievement = Σ(min(actual/target, 1) × weight) ÷ Σ weight, as a percentage.
 * KPIs with no positive target are skipped. Returns null when nothing is computable.
 */
export function summarizeKpis(kpis: Kpi[] | null | undefined) {
    const groups = new Map<string, { score: number; weight: number }>()
    let score = 0, weight = 0
    for (const k of kpis || []) {
        const r = ratio(k)
        if (r === null) continue
        const w = Number(k.weight) > 0 ? Number(k.weight) : 1
        score += r * w; weight += w
        const program = Array.isArray(k.program) ? k.program[0] : k.program
        const name = program?.name || 'Tanpa program'
        const g = groups.get(name) || { score: 0, weight: 0 }
        g.score += r * w; g.weight += w
        groups.set(name, g)
    }
    return {
        overall: weight ? Math.round((score / weight) * 1000) / 10 : null,
        perProgram: Array.from(groups, ([name, g]) => ({ name, capaian: Math.round((g.score / g.weight) * 1000) / 10 })),
    }
}
