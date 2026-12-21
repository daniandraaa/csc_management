'use client'

import { useState, useEffect, useRef, ReactNode } from 'react'
import { usePathname, useRouter } from 'next/navigation'
import { 
    AuthContext, 
    CurrentUser, 
    getStoredUser, 
    fetchSeasons, 
    loginUser, 
    logoutUser,
    SESSION_ENDED,
} from '@/lib/auth'
import { Season } from '@/lib/types'

export default function AuthProvider({ children }: { children: ReactNode }) {
    const [currentUser, setCurrentUser] = useState<CurrentUser | null>(null)
    const [currentSeason, setCurrentSeason] = useState<Season | null>(null)
    const [availableSeasons, setAvailableSeasons] = useState<Season[]>([])
    const [seasonError, setSeasonError] = useState<string | null>(null)
    const [sessionNotice, setSessionNotice] = useState<string | null>(null)
    const [loading, setLoading] = useState(true)
    const authOperation = useRef(0)
    const pathname = usePathname()
    const router = useRouter()

    useEffect(() => {
        const operation = ++authOperation.current
        const isCurrent = () => operation === authOperation.current
        async function initAuth() {
            const storedUser = getStoredUser()
            // The season is always derived from the database (seasons.is_active), never from storage.
            const { active, all, error } = await fetchSeasons()

            if (!isCurrent()) return
            setAvailableSeasons(all)
            setSeasonError(error)
            let validatedUser: CurrentUser | null = null
            if (storedUser?.id && active && storedUser.season_id === active.id) {
                validatedUser = await loginUser(storedUser.id, active.id, isCurrent)
            }
            if (!isCurrent()) return
            if (!validatedUser) {
                logoutUser()
                if (storedUser) setSessionNotice(SESSION_ENDED)
            }
            setCurrentSeason(active)
            setCurrentUser(validatedUser)
            setLoading(false)
        }
        initAuth()
        return () => { authOperation.current++ }
    }, [])

    useEffect(() => {
        if (!loading && !currentUser && 
            pathname !== '/login' && 
            !pathname.startsWith('/check-in') && 
            !pathname.startsWith('/track') &&
            !pathname.startsWith('/order-monitoring') &&
            !pathname.startsWith('/mitra') &&
            !pathname.startsWith('/daftar-agen')
        ) {
            router.push('/login')
        }
    }, [loading, currentUser, pathname, router])

    async function login(memberId: string, seasonId: string) {
        if (!currentSeason || seasonId !== currentSeason.id) {
            throw new Error('Periode aktif telah berubah. Muat ulang halaman lalu coba lagi.')
        }
        const operation = ++authOperation.current
        const isCurrent = () => operation === authOperation.current
        const user = await loginUser(memberId, seasonId, isCurrent)
        if (!isCurrent()) return
        if (!user) {
            setCurrentUser(null)
            throw new Error('Akun tidak aktif atau tidak terdaftar pada periode aktif. Muat ulang halaman lalu coba lagi.')
        }
        setSessionNotice(null)
        setCurrentUser(user)
        router.push('/dashboard')
    }

    function logout() {
        authOperation.current++
        logoutUser()
        setCurrentUser(null)
        router.push('/login')
    }

    if (loading) {
        return (
            <div style={{
                display: 'flex', alignItems: 'center', justifyContent: 'center',
                height: '100vh', background: '#f8fafc',
                fontFamily: 'Inter, system-ui, sans-serif'
            }}>
                <div style={{ textAlign: 'center' }}>
                    <img src="/logo.png" alt="CSC Logo" style={{
                        width: 48, height: 48, objectFit: 'contain',
                        margin: '0 auto 1rem',
                    }} />
                    <p style={{ color: '#64748b', fontSize: 14 }}>Loading Multi-Season CSC...</p>
                </div>
            </div>
        )
    }

    return (
        <AuthContext.Provider value={{ 
            currentUser, 
            currentSeason, 
            availableSeasons, 
            seasonError,
            sessionNotice,
            loading, 
            login, 
            logout, 
        }}>
            {children}
        </AuthContext.Provider>
    )
}
