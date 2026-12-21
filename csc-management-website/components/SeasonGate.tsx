'use client'

import { ReactNode } from 'react'
import { useCurrentUser } from '@/lib/auth'
import { requireSeasonId } from '@/lib/supabase'

/** Fail closed: dashboard pages only render (and query) with a valid active-season id. */
export default function SeasonGate({ children }: { children: ReactNode }) {
    const { currentUser } = useCurrentUser()
    if (!currentUser) return <div className="page-container" role="status">Memuat sesi...</div>
    try {
        requireSeasonId(currentUser.season_id)
    } catch {
        return <div className="page-container" role="alert">Periode aktif tidak ditemukan. Data tidak ditampilkan. Silakan masuk kembali.</div>
    }
    return <>{children}</>
}
