'use client'

import { createContext, useContext } from 'react'
import { supabase } from './supabase'
import { Season } from './types'

export interface CurrentUser {
    id: string
    full_name: string
    email: string | null
    role: string
    department: string
    position: string | null
    photo_url: string | null
    whatsapp: string | null
    kas_monthly_amount: number | null
    season_id?: string | null
    season_name?: string | null
    cabinet_name?: string | null
}

interface AuthContextType {
    currentUser: CurrentUser | null
    /** Always the single season marked active in Kelola Season; never chosen by the user. */
    currentSeason: Season | null
    availableSeasons: Season[]
    /** Set when the active season cannot be determined (0 or >1 active, or load failure). */
    seasonError: string | null
    /** Shown on the login page after a stored session was rejected. */
    sessionNotice: string | null
    loading: boolean
    login: (memberId: string, seasonId: string) => Promise<void>
    logout: () => void
}

const AuthContext = createContext<AuthContextType>({
    currentUser: null,
    currentSeason: null,
    availableSeasons: [],
    seasonError: null,
    sessionNotice: null,
    loading: true,
    login: async () => { },
    logout: () => { },
})

export function useCurrentUser() {
    const ctx = useContext(AuthContext)
    return ctx
}

export { AuthContext }

export const SEASON_LOAD_FAILED = 'Gagal memuat periode aktif. Silakan coba lagi atau hubungi administrator.'
export const NO_ACTIVE_SEASON = 'Belum ada periode aktif. Hubungi BOE untuk mengaktifkan periode di Kelola Season.'
export const MULTIPLE_ACTIVE_SEASONS = 'Terdapat lebih dari satu periode aktif. Hubungi BOE untuk memperbaikinya di Kelola Season.'
export const SESSION_ENDED = 'Sesi Anda berakhir karena akun tidak terdaftar pada periode aktif. Silakan masuk kembali.'

/** Resolves the one active season. Fails closed when there are 0 or more than 1. */
export async function fetchSeasons(): Promise<{ active: Season | null; all: Season[]; error: string | null }> {
    try {
        const { data, error } = await supabase
            .from('seasons')
            .select('*')
            .order('year_start', { ascending: false })
        if (error || !data) return { active: null, all: [], error: SEASON_LOAD_FAILED }
        const all = data as Season[]
        const actives = all.filter((s: Season) => s.is_active === true)
        if (actives.length === 0) return { active: null, all, error: NO_ACTIVE_SEASON }
        if (actives.length > 1) return { active: null, all, error: MULTIPLE_ACTIVE_SEASONS }
        return { active: actives[0], all, error: null }
    } catch (e) {
        console.warn('Could not fetch seasons:', e)
        return { active: null, all: [], error: SEASON_LOAD_FAILED }
    }
}

let authRevision = 0

export async function loginUser(memberId: string, seasonId?: string, isCurrent: () => boolean = () => true): Promise<CurrentUser | null> {
    // The existing schema binds each account row to exactly one season.
    // Never retry an unscoped query when season/password schema is unavailable.
    if (!isCurrent()) return null
    logoutUser()
    const revision = authRevision
    if (!memberId || !seasonId) return null
    let memberData: any
    let membership: any
    let seasonDetails: Season
    try {
        const memberResult = await supabase
            .from('members')
            .select('id, full_name, email, role, department, position, photo_url, whatsapp, kas_monthly_amount, current_season_id, is_active')
            .eq('id', memberId)
            .eq('current_season_id', seasonId)
            .eq('is_active', true)
            .single()
        if (memberResult.error || !memberResult.data || memberResult.data.current_season_id !== seasonId || memberResult.data.is_active !== true) return null
        memberData = memberResult.data

        // The season must still be the active one (it may have changed in Kelola Season mid-flow).
        const seasonResult = await supabase.from('seasons').select('*').eq('id', seasonId).eq('is_active', true).single()
        if (seasonResult.error || !seasonResult.data || seasonResult.data.is_active !== true) return null
        seasonDetails = seasonResult.data

        const membershipResult = await supabase
            .from('season_memberships')
            .select('role, department, position, is_active')
            .eq('member_id', memberId)
            .eq('season_id', seasonId)
            .single()
        if (membershipResult.error || !membershipResult.data || membershipResult.data.is_active !== true) return null
        membership = membershipResult.data
    } catch {
        return null
    }

    const user: CurrentUser = {
        id: memberData.id,
        full_name: memberData.full_name,
        email: memberData.email,
        role: membership.role || memberData.role,
        department: membership.department || memberData.department,
        position: membership.position ?? memberData.position,
        photo_url: memberData.photo_url,
        whatsapp: memberData.whatsapp,
        kas_monthly_amount: memberData.kas_monthly_amount,
        season_id: seasonId,
        season_name: seasonDetails?.name || null,
        cabinet_name: seasonDetails?.cabinet_name || null,
    }

    if (revision !== authRevision || !isCurrent()) return null
    localStorage.setItem('csc_current_user', JSON.stringify(user))
    if (seasonDetails) {
        localStorage.setItem('csc_current_season', JSON.stringify(seasonDetails))
    }
    return user
}

export function logoutUser() {
    authRevision++
    localStorage.removeItem('csc_current_user')
    localStorage.removeItem('csc_current_season')
}

export function getStoredUser(): CurrentUser | null {
    if (typeof window === 'undefined') return null
    const stored = localStorage.getItem('csc_current_user')
    if (stored) {
        try {
            return JSON.parse(stored) as CurrentUser
        } catch {
            return null
        }
    }
    return null
}
