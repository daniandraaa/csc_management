'use client'

import { useState, useEffect } from 'react'
import { supabase } from '@/lib/supabase'
import { useCurrentUser } from '@/lib/auth'
import { canPerformAction } from '@/lib/rbac'
import { formatDateShort } from '@/lib/utils'
import { CalendarCheck, Plus, X, Users, RefreshCw, CheckSquare, Clock, BarChart3, Trash2, FileText, QrCode } from 'lucide-react'
import { exportToPdf } from '@/lib/export'
import { QRCodeCanvas } from 'qrcode.react'

export default function AttendancePage() {
    const { currentUser } = useCurrentUser()
    const seasonId = currentUser?.season_id ?? ''
    const [sessions, setSessions] = useState<any[]>([])
    const [members, setMembers] = useState<any[]>([])
    const [loading, setLoading] = useState(true)

    // Filters
    const [searchTerm, setSearchTerm] = useState('')
    const [filterCategory, setFilterCategory] = useState('')

    // Generate modal states
    const [showGenerate, setShowGenerate] = useState(false)
    const [sourceType, setSourceType] = useState<'timeline' | 'program' | 'invitation'>('timeline')
    const [sourceItems, setSourceItems] = useState<any[]>([])
    const [selectedSource, setSelectedSource] = useState<any>(null)

    // Member selection modal
    const [showMemberSelect, setShowMemberSelect] = useState(false)
    const [selectedMembers, setSelectedMembers] = useState<{id: string, role: 'Peserta' | 'Panitia'}[]>([])
    const [memberSearchTerm, setMemberSearchTerm] = useState('')
    const [targetSessionId, setTargetSessionId] = useState<string | null>(null) // For adding to existing
    const [sessionTitle, setSessionTitle] = useState('')
    const [sessionDate, setSessionDate] = useState('')
    const [sessionDeadline, setSessionDeadline] = useState('')
    const [sessionDesc, setSessionDesc] = useState('')
    const [allowExternal, setAllowExternal] = useState(false)

    // Detail modal
    const [showDetail, setShowDetail] = useState<string | null>(null)
    const [sessionMembers, setSessionMembers] = useState<any[]>([])

    // Member Summary State
    const [showMemberSummary, setShowMemberSummary] = useState(false)
    const [memberSummaryData, setMemberSummaryData] = useState<any[]>([])
    const [summaryLoading, setSummaryLoading] = useState(false)
    const [summaryFilterType, setSummaryFilterType] = useState<'all'|'month'|'quarter'>('all')
    const [summaryMonth, setSummaryMonth] = useState(new Date().getMonth()) // 0-11
    const [summaryYear, setSummaryYear] = useState(new Date().getFullYear())
    const [summaryQuarter, setSummaryQuarter] = useState(Math.floor(new Date().getMonth() / 3) + 1) // 1-4

    // QR modal states
    const [showQR, setShowQR] = useState<any>(null)
    const [qrTab, setQrTab] = useState<'token' | 'link'>('token')
    const [generatingQR, setGeneratingQR] = useState(false)

    const canCreate = canPerformAction(currentUser, '/hr/attendance', 'create')

    useEffect(() => { loadData() }, [])

    async function loadData() {
        setLoading(true)
        const { data } = await supabase.from('attendance_sessions')
            .select('*, creator:members!attendance_sessions_created_by_fkey(full_name)').eq('season_id', seasonId)
            .order('event_date', { ascending: false })

        let timelineTypes: Record<string, string> = {}
        if (data && data.length > 0) {
            const timelineIds = data.filter((s: any) => s.source_type === 'timeline' && s.source_id).map((s: any) => s.source_id)
            if (timelineIds.length > 0) {
                const { data: timelines } = await supabase.from('timeline_entries').select('id, type').eq('season_id', seasonId).in('id', timelineIds)
                timelines?.forEach((t: any) => timelineTypes[t.id] = t.type)
            }
        }

        // For each session, get member counts
        if (data) {
            const enriched = await Promise.all(data.map(async (s: any) => {
                const { data: members } = await supabase.from('attendance_session_members')
                    .select('status').eq('season_id', seasonId)
                    .eq('session_id', s.id)
                const total = members?.length || 0
                const present = members?.filter(m => m.status === 'present').length || 0
                const absent = members?.filter(m => m.status === 'absent' || m.status === 'alpa').length || 0
                const pending = members?.filter(m => m.status === 'pending').length || 0
                return { ...s, _total: total, _present: present, _absent: absent, _pending: pending, _timeline_type: timelineTypes[s.source_id] || null }
            }))
            setSessions(enriched)
        } else {
            setSessions([])
        }

        const { data: m } = await supabase.from('members')
            .select('id,full_name,department,role').eq('current_season_id', seasonId)
            .neq('role', 'Business Partner')
            .order('full_name')
        setMembers(m || [])
        setLoading(false)
    }

    async function loadSources(type: string) {
        setSourceType(type as any)
        if (type === 'timeline') {
            const { data } = await supabase.from('timeline_entries')
                .select('*').eq('season_id', seasonId).in('type', ['meeting', 'activity', 'event']).order('event_date', { ascending: false }).limit(30)
            setSourceItems(data || [])
        } else if (type === 'program') {
            const { data } = await supabase.from('programs')
                .select('*, department:departments(name)').eq('season_id', seasonId).order('start_date', { ascending: false }).limit(30)
            setSourceItems(data || [])
        } else if (type === 'invitation') {
            const { data } = await supabase.from('guest_invitations')
                .select('*').eq('season_id', seasonId).order('event_date', { ascending: false }).limit(30)
            setSourceItems(data || [])
        }
    }

    function selectSource(item: any) {
        setSelectedSource(item)
        if (sourceType === 'timeline') {
            setSessionTitle(item.title)
            setSessionDate(item.event_date)
            setSessionDesc(item.description || '')
        } else if (sourceType === 'program') {
            setSessionTitle(item.name)
            setSessionDate(item.start_date || new Date().toISOString().split('T')[0])
            setSessionDesc(item.description || '')
        } else if (sourceType === 'invitation') {
            setSessionTitle(item.event_name)
            setSessionDate(item.event_date || new Date().toISOString().split('T')[0])
            setSessionDesc(item.description || '')
        }
        setTargetSessionId(null)
        setShowGenerate(false)
        setShowMemberSelect(true)
        setSelectedMembers([])
        setMemberSearchTerm('')
    }

    function toggleMember(id: string) {
        setSelectedMembers(prev => {
            const exists = prev.find(m => m.id === id)
            if (exists) return prev.filter(m => m.id !== id)
            return [...prev, { id, role: 'Peserta' }]
        })
    }

    function updateMemberRole(id: string, role: 'Peserta' | 'Panitia') {
        setSelectedMembers(prev => prev.map(m => m.id === id ? { ...m, role } : m))
    }

    function toggleAll() {
        if (selectedMembers.length === members.length) {
            setSelectedMembers([])
        } else {
            setSelectedMembers(members.map(m => ({ id: m.id, role: 'Peserta' })))
        }
    }

    async function createSession() {
        if (targetSessionId) {
            // Adding to existing session
            const memberPayload = selectedMembers.map(m => ({
                session_id: targetSessionId,
                member_id: m.id,
                role_type: m.role
            }))
            await supabase.from('attendance_session_members').upsert(memberPayload, { onConflict: 'session_id,member_id' })
            loadSessionDetail(targetSessionId)
            setShowMemberSelect(false)
            setTargetSessionId(null)
            setSelectedMembers([])
            loadData()
            return
        }

        if (!sessionTitle || !sessionDate || selectedMembers.length === 0) {
            alert('Harap isi judul, tanggal, dan pilih minimal 1 anggota.')
            return
        }

        const { data: session, error } = await supabase.from('attendance_sessions').insert({
            source_type: sourceType,
            source_id: selectedSource?.id || null,
            title: sessionTitle,
            description: sessionDesc || null,
            event_date: sessionDate,
            deadline: sessionDeadline || null,
            created_by: currentUser?.id,
            allow_external: allowExternal,
        }).select().single()

        if (error || !session) {
            alert('Gagal membuat sesi kehadiran.')
            return
        }

        // Add members
        const memberPayload = selectedMembers.map(m => ({
            session_id: session.id,
            member_id: m.id,
            role_type: m.role
        }))
        await supabase.from('attendance_session_members').insert(memberPayload)

        setShowMemberSelect(false)
        setSelectedSource(null)
        setSessionTitle('')
        setSessionDate('')
        setSessionDeadline('')
        setSessionDesc('')
        setSelectedMembers([])
        loadData()
    }

    async function deleteSession(id: string) {
        if (confirm('Hapus sesi kehadiran ini?')) {
            await supabase.from('attendance_sessions').delete().eq('id', id)
            loadData()
        }
    }

    async function loadSessionDetail(sessionId: string) {
        const { data } = await supabase.from('attendance_session_members')
            .select('*, member:members(id,full_name,department,role)').eq('season_id', seasonId)
            .eq('session_id', sessionId)
            .order('member(full_name)')
        setSessionMembers(data || [])
        setShowDetail(sessionId)
    }

    async function updateMemberStatus(id: string, status: string) {
        await supabase.from('attendance_session_members').update({ status }).eq('id', id)
        if (showDetail) loadSessionDetail(showDetail)
        loadData()
    }

    async function handleShowQR(session: any) {
        if (!session.qr_token) {
            setGeneratingQR(true)
            const newToken = `csc-atd-${session.id}-${Math.random().toString(36).substring(2, 9)}`
            const { data, error } = await supabase
                .from('attendance_sessions')
                .update({ qr_token: newToken })
                .eq('id', session.id)
                .select()
                .single()
            
            if (error) {
                console.error('QR Generation Error:', error)
                alert(`Gagal generate QR Token: ${error.message}. Pastikan Anda sudah menjalankan script SQL untuk menambahkan kolom qr_token.`)
            } else {
                setShowQR(data)
                loadData()
            }
            setGeneratingQR(false)
        } else {
            setShowQR(session)
        }
    }

    async function loadMemberSummary(type = summaryFilterType, month = summaryMonth, year = summaryYear, quarter = summaryQuarter) {
        setSummaryLoading(true)
        setShowMemberSummary(true)
        
        let sessionQuery = supabase.from('attendance_sessions').select('id').eq('season_id', seasonId)
        if (type === 'month') {
            const startDate = new Date(year, month, 1).toISOString();
            const endDate = new Date(year, month + 1, 0, 23, 59, 59).toISOString();
            sessionQuery = sessionQuery.gte('event_date', startDate).lte('event_date', endDate);
        } else if (type === 'quarter') {
            const startMonth = (quarter - 1) * 3;
            const startDate = new Date(year, startMonth, 1).toISOString();
            const endDate = new Date(year, startMonth + 3, 0, 23, 59, 59).toISOString();
            sessionQuery = sessionQuery.gte('event_date', startDate).lte('event_date', endDate);
        }

        const { data: validSessions } = await sessionQuery;
        const validSessionIds = validSessions ? validSessions.map((s: any) => s.id) : [];

        let attendanceData: any[] = [];
        if (type !== 'all' && validSessionIds.length === 0) {
            attendanceData = []; // no sessions in period
        } else if (type !== 'all') {
            const { data } = await supabase.from('attendance_session_members')
                .select('member_id, status').eq('season_id', seasonId)
                .in('session_id', validSessionIds);
            attendanceData = data || [];
        } else {
            const { data } = await supabase.from('attendance_session_members')
                .select('member_id, status').eq('season_id', seasonId);
            attendanceData = data || [];
        }

        const summaryMap: Record<string, { total: number, present: number }> = {}
        attendanceData.forEach(a => {
            if (!summaryMap[a.member_id]) summaryMap[a.member_id] = { total: 0, present: 0 }
            summaryMap[a.member_id].total++
            if (a.status === 'present') summaryMap[a.member_id].present++
        })

        const summary = members.map(m => {
            const stats = summaryMap[m.id] || { total: 0, present: 0 }
            return {
                ...m,
                total: stats.total,
                present: stats.present,
                rate: stats.total > 0 ? (stats.present / stats.total) * 100 : 0
            }
        })
        
        summary.sort((a, b) => b.rate - a.rate)
        setMemberSummaryData(summary)
        setSummaryLoading(false)
    }

    const statusLabels: Record<string, string> = {
        present: 'Hadir', absent: 'Tidak Hadir', excused: 'Izin', pending: 'Menunggu', alpa: 'Alpa',
    }
    const statusColors: Record<string, string> = {
        present: '#16a34a', absent: '#dc2626', excused: '#2563eb', pending: '#f59e0b', alpa: '#991b1b',
    }

    const filteredSessions = sessions.filter(s => {
        const matchSearch = s.title?.toLowerCase().includes(searchTerm.toLowerCase()) || s.description?.toLowerCase().includes(searchTerm.toLowerCase());
        const matchCategory = filterCategory 
            ? (['meeting', 'activity', 'event'].includes(filterCategory) 
                ? (s.source_type === 'timeline' && s._timeline_type === filterCategory) 
                : s.source_type === filterCategory)
            : true;
        return matchSearch && matchCategory;
    });

    return (
        <div>
            <div className="topbar"><div className="topbar-title">Kehadiran & Event</div></div>
            <div className="page-container">
                <h1 className="page-title">Kelola Kehadiran</h1>
                <p className="page-subtitle">Generate sesi kehadiran dari timeline, program kerja, atau undangan</p>

                <div className="toolbar">
                    <div className="toolbar-left" style={{ display: 'flex', gap: '0.75rem', alignItems: 'center', flexWrap: 'wrap' }}>
                        <span style={{ fontSize: '0.875rem', color: 'var(--color-text-secondary)' }}>
                            {filteredSessions.length} sesi kehadiran
                        </span>
                        <input 
                            className="form-input" 
                            placeholder="Cari sesi..." 
                            style={{ padding: '0.4rem 0.8rem', width: '200px' }} 
                            value={searchTerm} 
                            onChange={e => setSearchTerm(e.target.value)} 
                        />
                        <select 
                            className="form-select" 
                            style={{ padding: '0.4rem 0.8rem', width: 'auto' }} 
                            value={filterCategory} 
                            onChange={e => setFilterCategory(e.target.value)}
                        >
                            <option value="">Semua Kategori</option>
                            <option value="timeline">Timeline</option>
                            <option value="program">Program Kerja</option>
                            <option value="invitation">Undangan</option>
                            <option value="meeting">Rapat (Timeline)</option>
                            <option value="activity">Kegiatan (Timeline)</option>
                            <option value="event">Event (Timeline)</option>
                        </select>
                    </div>
                    <div className="toolbar-right">
                        <button className="btn btn-secondary" onClick={() => loadMemberSummary()}>
                            <BarChart3 size={16} /> Rekap Anggota
                        </button>
                        {canCreate && (
                            <button className="btn btn-primary" onClick={() => { setShowGenerate(true); loadSources('timeline') }}>
                                <RefreshCw size={16} /> Generate Kehadiran
                            </button>
                        )}
                    </div>
                </div>

                {/* Session Cards */}
                {loading ? (
                    <div className="card" style={{ textAlign: 'center', padding: '3rem' }}>Memuat...</div>
                ) : filteredSessions.length === 0 ? (
                    <div className="card"><div className="empty-state"><CalendarCheck size={48} /><h3>Belum ada sesi kehadiran</h3><p>Klik &quot;Generate Kehadiran&quot; untuk membuat sesi baru dari daftar kegiatan, atau sesuaikan filter pencarian.</p></div></div>
                ) : (
                    <div className="cards-grid">
                        {filteredSessions.map((s: any) => {
                            const rate = s._total > 0 ? ((s._present / s._total) * 100) : 0
                            const isExpired = s.deadline && new Date() > new Date(s.deadline)
                            return (
                                <div key={s.id} className="card">
                                    <div style={{ display: 'flex', justifyContent: 'space-between', marginBottom: '0.5rem' }}>
                                        <span className="badge badge-info">{s.source_type}</span>
                                        <span style={{ fontSize: '0.75rem', color: 'var(--color-text-tertiary)' }}>{formatDateShort(s.event_date)}</span>
                                    </div>
                                    <h3 style={{ fontWeight: 600, fontSize: '1rem', marginBottom: '0.25rem' }}>{s.title}</h3>
                                    {s.description && <p style={{ fontSize: '0.8125rem', color: 'var(--color-text-secondary)', marginBottom: '0.5rem' }}>{s.description}</p>}

                                    {/* Attendance Stats */}
                                    <div style={{ display: 'flex', gap: '0.75rem', marginBottom: '0.5rem', fontSize: '0.75rem' }}>
                                        <span style={{ color: '#16a34a', fontWeight: 600 }}>✓ {s._present} Hadir</span>
                                        <span style={{ color: '#dc2626', fontWeight: 600 }}>✗ {s._absent} Tidak Hadir</span>
                                        <span style={{ color: '#f59e0b', fontWeight: 600 }}>⏳ {s._pending} Menunggu</span>
                                    </div>

                                    {/* Progress Bar */}
                                    <div style={{ marginBottom: '0.5rem' }}>
                                        <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: '0.75rem', color: 'var(--color-text-tertiary)', marginBottom: 4 }}>
                                            <span>{s._total} anggota</span>
                                            <span style={{ fontWeight: 600, color: rate >= 75 ? '#16a34a' : rate >= 50 ? '#f59e0b' : '#dc2626' }}>{rate.toFixed(0)}%</span>
                                        </div>
                                        <div className="progress-bar">
                                            <div className={`progress-bar-fill ${rate >= 75 ? 'success' : rate >= 50 ? 'warning' : 'danger'}`} style={{ width: `${rate}%` }} />
                                        </div>
                                    </div>

                                    {s.deadline && (
                                        <p style={{ fontSize: '0.75rem', color: isExpired ? '#dc2626' : 'var(--color-text-tertiary)', marginBottom: '0.5rem' }}>
                                            ⏰ Batas: {new Date(s.deadline).toLocaleString('id-ID', { day: 'numeric', month: 'short', year: 'numeric', hour: '2-digit', minute: '2-digit' })}
                                            {isExpired && ' (Lewat)'}
                                        </p>
                                    )}

                                    <div style={{ display: 'flex', gap: '0.5rem', marginTop: '0.75rem', borderTop: '1px solid var(--color-border-primary)', paddingTop: '0.75rem' }}>
                                        <button className="btn btn-secondary btn-sm" onClick={() => loadSessionDetail(s.id)}>
                                            <Users size={14} /> Detail
                                        </button>
                                        <button 
                                            className={`btn ${s.qr_token ? 'btn-primary' : 'btn-secondary'} btn-sm`} 
                                            onClick={() => handleShowQR(s)}
                                            disabled={generatingQR}
                                        >
                                            <QrCode size={14} /> {s.qr_token ? 'QR Code' : 'Gen QR'}
                                        </button>
                                        {s.allow_external && (
                                            <button className="btn btn-secondary btn-sm" onClick={() => window.open(`/check-in/external?sessionId=${s.id}`, '_blank')}>
                                                <FileText size={14} /> Link Eksternal
                                            </button>
                                        )}
                                        {canCreate && (
                                            <button className="btn btn-ghost btn-sm" style={{ color: 'var(--color-danger)' }} onClick={() => deleteSession(s.id)}>
                                                <Trash2 size={14} />
                                            </button>
                                        )}
                                    </div>
                                </div>
                            )
                        })}
                    </div>
                )}

                {/* Generate Source Modal */}
                {showGenerate && (
                    <div className="modal-overlay" onClick={() => setShowGenerate(false)}>
                        <div className="modal-content" onClick={e => e.stopPropagation()} style={{ maxWidth: 700 }}>
                            <div className="modal-header"><h2>Generate Kehadiran</h2><button className="btn btn-ghost btn-icon" onClick={() => setShowGenerate(false)}><X size={18} /></button></div>
                            <div className="modal-body">
                                <p style={{ fontSize: '0.8125rem', color: 'var(--color-text-secondary)', marginBottom: '1rem' }}>Pilih sumber kegiatan untuk membuat sesi kehadiran:</p>

                                {/* Source Type Tabs */}
                                <div style={{ display: 'flex', gap: '0.5rem', marginBottom: '1rem' }}>
                                    <button className={`btn ${sourceType === 'timeline' ? 'btn-primary' : 'btn-secondary'} btn-sm`} onClick={() => loadSources('timeline')}>Timeline</button>
                                    <button className={`btn ${sourceType === 'program' ? 'btn-primary' : 'btn-secondary'} btn-sm`} onClick={() => loadSources('program')}>Program Kerja</button>
                                    <button className={`btn ${sourceType === 'invitation' ? 'btn-primary' : 'btn-secondary'} btn-sm`} onClick={() => loadSources('invitation')}>Undangan</button>
                                </div>

                                <div style={{ maxHeight: 400, overflowY: 'auto' }}>
                                    {sourceItems.length === 0 ? (
                                        <p style={{ textAlign: 'center', padding: '2rem', color: '#94a3b8' }}>Tidak ada data</p>
                                    ) : sourceItems.map((item: any) => (
                                        <div key={item.id} style={{
                                            display: 'flex', justifyContent: 'space-between', alignItems: 'center',
                                            padding: '0.75rem', borderRadius: 8,
                                            border: '1px solid var(--color-border-primary)', marginBottom: '0.5rem',
                                        }}>
                                            <div>
                                                <div style={{ fontWeight: 500, fontSize: '0.875rem' }}>
                                                    {item.title || item.name || item.event_name}
                                                </div>
                                                <div style={{ fontSize: '0.75rem', color: '#64748b' }}>
                                                    {formatDateShort(item.event_date || item.start_date)}
                                                    {item.location && ` · ${item.location}`}
                                                    {item.department?.name && ` · ${item.department.name}`}
                                                    {item.event_location && ` · ${item.event_location}`}
                                                </div>
                                            </div>
                                            <button className="btn btn-primary btn-sm" onClick={() => selectSource(item)}>Pilih</button>
                                        </div>
                                    ))}
                                </div>
                            </div>
                        </div>
                    </div>
                )}

                {/* Member Selection Modal */}
                {showMemberSelect && (
                    <div className="modal-overlay" onClick={() => setShowMemberSelect(false)}>
                        <div className="modal-content" onClick={e => e.stopPropagation()} style={{ maxWidth: 700 }}>
                            <div className="modal-header"><h2>Buat Sesi Kehadiran</h2><button className="btn btn-ghost btn-icon" onClick={() => setShowMemberSelect(false)}><X size={18} /></button></div>
                            <div className="modal-body">
                                {!targetSessionId && (
                                    <>
                                        <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: '1rem' }}>
                                            <div className="form-group"><label className="form-label">Judul *</label><input className="form-input" value={sessionTitle} onChange={e => setSessionTitle(e.target.value)} /></div>
                                            <div className="form-group"><label className="form-label">Tanggal *</label><input className="form-input" type="date" value={sessionDate} onChange={e => setSessionDate(e.target.value)} /></div>
                                        </div>
                                        <div className="form-group"><label className="form-label">Deskripsi</label><input className="form-input" value={sessionDesc} onChange={e => setSessionDesc(e.target.value)} /></div>
                                        <div className="form-group"><label className="form-label">Batas Waktu Pengisian</label><input className="form-input" type="datetime-local" value={sessionDeadline} onChange={e => setSessionDeadline(e.target.value)} /></div>
                                        <div className="form-group">
                                            <label style={{ display: 'flex', alignItems: 'center', gap: '0.5rem', cursor: 'pointer', fontSize: '0.875rem' }}>
                                                <input type="checkbox" checked={allowExternal} onChange={e => setAllowExternal(e.target.checked)} />
                                                Izinkan Check-in Eksternal (Link Publik)
                                            </label>
                                        </div>
                                    </>
                                )}

                                <div style={{ borderTop: targetSessionId ? 'none' : '1px solid var(--color-border-primary)', paddingTop: targetSessionId ? 0 : '1rem', marginTop: targetSessionId ? 0 : '0.5rem' }}>
                                    <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', marginBottom: '0.75rem' }}>
                                        <label className="form-label" style={{ margin: 0 }}>Pilih Anggota ({selectedMembers.length}/{members.length})</label>
                                        <button className="btn btn-secondary btn-sm" onClick={toggleAll}>
                                            <CheckSquare size={14} /> {selectedMembers.length === members.length ? 'Hapus Semua' : 'Pilih Semua'}
                                        </button>
                                    </div>
                                    <input 
                                        className="form-input" 
                                        placeholder="Cari nama, bidang, atau role..." 
                                        value={memberSearchTerm}
                                        onChange={e => setMemberSearchTerm(e.target.value)}
                                        style={{ marginBottom: '0.75rem' }}
                                    />
                                    <div style={{ maxHeight: 350, overflowY: 'auto', border: '1px solid var(--color-border-primary)', borderRadius: 8, padding: '0.5rem' }}>
                                        {members.filter(m => 
                                            m.full_name?.toLowerCase().includes(memberSearchTerm.toLowerCase()) || 
                                            m.department?.toLowerCase().includes(memberSearchTerm.toLowerCase()) ||
                                            m.role?.toLowerCase().includes(memberSearchTerm.toLowerCase())
                                        ).map((m: any) => {
                                            const selected = selectedMembers.find(sm => sm.id === m.id)
                                            return (
                                                <div key={m.id} style={{
                                                    display: 'flex', alignItems: 'center', gap: '0.75rem',
                                                    padding: '0.5rem 0.75rem', borderRadius: 6,
                                                    background: selected ? 'var(--color-brand-50)' : 'transparent',
                                                    marginBottom: 2
                                                }}>
                                                    <input type="checkbox" checked={!!selected} onChange={() => toggleMember(m.id)} />
                                                    <div style={{ flex: 1 }}>
                                                        <div style={{ fontWeight: 500, fontSize: '0.875rem' }}>{m.full_name}</div>
                                                        <div style={{ fontSize: '0.75rem', color: 'var(--color-text-tertiary)' }}>{m.department} · {m.role}</div>
                                                    </div>
                                                    {selected && (
                                                        <select 
                                                            className="form-select" 
                                                            style={{ width: 'auto', padding: '0.15rem 0.5rem', fontSize: '0.7rem' }}
                                                            value={selected.role}
                                                            onChange={(e) => updateMemberRole(m.id, e.target.value as any)}
                                                        >
                                                            <option value="Peserta">Peserta</option>
                                                            <option value="Panitia">Panitia</option>
                                                        </select>
                                                    )}
                                                </div>
                                            )
                                        })}
                                    </div>
                                </div>
                            </div>
                            <div className="modal-footer">
                                <button className="btn btn-secondary" onClick={() => setShowMemberSelect(false)}>Batal</button>
                                <button className="btn btn-primary" onClick={createSession} disabled={selectedMembers.length === 0 || (!targetSessionId && (!sessionTitle || !sessionDate))}>
                                    <Plus size={16} /> {targetSessionId ? 'Tambah Terpilih' : 'Buat Sesi'} ({selectedMembers.length})
                                </button>
                            </div>
                        </div>
                    </div>
                )}

                {/* Session Detail Modal */}
                {showDetail && (
                    <div className="modal-overlay" onClick={() => setShowDetail(null)}>
                        <div className="modal-content" onClick={e => e.stopPropagation()} style={{ maxWidth: 700 }}>
                            <div className="modal-header">
                                <div>
                                    <h2 style={{ marginBottom: 4 }}>Detail Kehadiran</h2>
                                    <div style={{ fontSize: '0.75rem', color: 'var(--color-text-tertiary)' }}>{sessions.find(s => s.id === showDetail)?.title}</div>
                                </div>
                                <div style={{ display: 'flex', gap: '0.5rem' }}>
                                    <button className="btn btn-primary btn-sm" onClick={() => {
                                        setTargetSessionId(showDetail);
                                        const existingIds = sessionMembers.map(sm => sm.member_id);
                                        setSelectedMembers(sessionMembers.map(sm => ({ id: sm.member_id, role: sm.role_type || 'Peserta' })));
                                        setShowMemberSelect(true);
                                    }}>
                                        <Plus size={14} /> Tambah Anggota
                                    </button>
                                    <button className="btn btn-ghost btn-icon" onClick={() => setShowDetail(null)}><X size={18} /></button>
                                </div>
                            </div>
                            <div className="modal-body">
                                {/* Stats */}
                                <div style={{ display: 'flex', gap: '0.5rem', marginBottom: '1rem', flexWrap: 'wrap' }}>
                                    {['present', 'absent', 'excused', 'alpa', 'pending'].map(status => {
                                        const count = sessionMembers.filter(m => m.status === status).length
                                        return (
                                            <div key={status} style={{
                                                padding: '0.4rem 0.6rem', borderRadius: 8,
                                                background: status === 'present' ? '#f0fdf4' : status === 'pending' ? '#fef3c7' : '#fee2e2',
                                                fontSize: '0.75rem',
                                            }}>
                                                <strong style={{ color: statusColors[status] }}>{count}</strong>{' '}
                                                <span style={{ color: '#64748b' }}>{statusLabels[status]}</span>
                                            </div>
                                        )
                                    })}
                                </div>

                                {sessionMembers.length === 0 ? (
                                    <p style={{ textAlign: 'center', color: '#94a3b8', padding: '1rem' }}>Belum ada anggota</p>
                                ) : (
                                    <div className="data-table-container">
                                        <table className="data-table">
                                            <thead><tr><th>Nama</th><th>Peran</th><th>Status</th>{canCreate && <th>Ubah</th>}</tr></thead>
                                            <tbody>
                                                {sessionMembers.map((m: any) => (
                                                    <tr key={m.id}>
                                                        <td style={{ fontWeight: 500, whiteSpace: 'nowrap' }}>
                                                            {m.member?.full_name || m.external_name}
                                                            {m.is_external && <span className="badge badge-secondary" style={{ fontSize: '0.625rem', marginLeft: 6 }}>EKSTERNAL</span>}
                                                            <div style={{ fontSize: '0.75rem', color: '#64748b', fontWeight: 400 }}>{m.member?.department || m.external_org || '-'}</div>
                                                            {m.is_external && m.external_phone && <div style={{ fontSize: '0.75rem', color: '#64748b', fontWeight: 400 }}>{m.external_phone}</div>}
                                                        </td>
                                                        <td>
                                                            <span className={`badge ${m.role_type === 'Panitia' ? 'badge-primary' : 'badge-ghost'}`} style={{ fontSize: '0.625rem' }}>
                                                                {m.role_type || 'Peserta'}
                                                            </span>
                                                        </td>
                                                        <td>
                                                            <span style={{
                                                                display: 'inline-block', padding: '0.15rem 0.5rem', borderRadius: 6,
                                                                fontSize: '0.6875rem', fontWeight: 600,
                                                                background: m.status === 'present' ? '#dcfce7' : m.status === 'pending' ? '#fef3c7' : '#fee2e2',
                                                                color: statusColors[m.status] || '#475569',
                                                                whiteSpace: 'nowrap'
                                                            }}>{statusLabels[m.status] || m.status}</span>
                                                        </td>
                                                        {canCreate && (
                                                            <td>
                                                                <select className="form-select" style={{ width: 'auto', padding: '0.25rem 0.5rem', fontSize: '0.75rem', minWidth: '100px' }}
                                                                    value={m.status} onChange={e => updateMemberStatus(m.id, e.target.value)}>
                                                                    <option value="pending">Menunggu</option>
                                                                    <option value="present">Hadir</option>
                                                                    <option value="absent">Tidak Hadir</option>
                                                                    <option value="excused">Izin</option>
                                                                    <option value="alpa">Alpa</option>
                                                                </select>
                                                            </td>
                                                        )}
                                                    </tr>
                                                ))}
                                            </tbody>
                                        </table>
                                    </div>
                                )}
                            </div>
                        </div>
                    </div>
                )}

                {/* Member Summary Modal */}
                {showMemberSummary && (
                    <div className="modal-overlay" onClick={() => setShowMemberSummary(false)}>
                        <div className="modal-content" onClick={e => e.stopPropagation()} style={{ maxWidth: 800, display: 'flex', flexDirection: 'column', maxHeight: '90vh', overflow: 'hidden' }}>
                            <div className="modal-header" style={{ flexShrink: 0 }}>
                                <div>
                                                    <h2 style={{ marginBottom: 4, fontSize: '1.25rem' }}>Rekap Kehadiran Anggota</h2>
                                                    <p style={{ fontSize: '0.8125rem', color: '#64748b' }}>Persentase kehadiran anggota.</p>
                                                </div>
                                                <button className="btn btn-ghost btn-icon" onClick={() => setShowMemberSummary(false)}><X size={18} /></button>
                                            </div>
                                            <div style={{ padding: '0 1.5rem', marginBottom: '1rem', display: 'flex', gap: '0.5rem', flexWrap: 'wrap', alignItems: 'center', flexShrink: 0 }}>
                                                <select className="form-select" style={{ width: 'auto' }} value={summaryFilterType} onChange={e => {
                                                    setSummaryFilterType(e.target.value as any);
                                                    loadMemberSummary(e.target.value as any, summaryMonth, summaryYear, summaryQuarter);
                                                }}>
                                                    <option value="all">Semua Waktu</option>
                                                    <option value="month">Per Bulan</option>
                                                    <option value="quarter">Per Kuartal</option>
                                                </select>
                                                
                                                {summaryFilterType === 'month' && (
                                                    <select className="form-select" style={{ width: 'auto' }} value={summaryMonth} onChange={e => {
                                                        const m = parseInt(e.target.value);
                                                        setSummaryMonth(m);
                                                        loadMemberSummary('month', m, summaryYear, summaryQuarter);
                                                    }}>
                                                        {['Jan','Feb','Mar','Apr','Mei','Jun','Jul','Agu','Sep','Okt','Nov','Des'].map((m, i) => (
                                                            <option key={i} value={i}>{m}</option>
                                                        ))}
                                                    </select>
                                                )}
                                                
                                                {summaryFilterType === 'quarter' && (
                                                    <select className="form-select" style={{ width: 'auto' }} value={summaryQuarter} onChange={e => {
                                                        const q = parseInt(e.target.value);
                                                        setSummaryQuarter(q);
                                                        loadMemberSummary('quarter', summaryMonth, summaryYear, q);
                                                    }}>
                                                        <option value={1}>Q1</option>
                                                        <option value={2}>Q2</option>
                                                        <option value={3}>Q3</option>
                                                        <option value={4}>Q4</option>
                                                    </select>
                                                )}

                                                {(summaryFilterType === 'month' || summaryFilterType === 'quarter') && (
                                                    <select className="form-select" style={{ width: 'auto' }} value={summaryYear} onChange={e => {
                                                        const y = parseInt(e.target.value);
                                                        setSummaryYear(y);
                                                        loadMemberSummary(summaryFilterType, summaryMonth, y, summaryQuarter);
                                                    }}>
                                                        {[2024, 2025, 2026, 2027].map(y => <option key={y} value={y}>{y}</option>)}
                                                    </select>
                                                )}
                                            </div>
                                            <div className="modal-body" style={{ paddingTop: 0, flex: 1, overflowY: 'auto' }}>
                                {summaryLoading ? (
                                    <p style={{ textAlign: 'center', padding: '2rem' }}>Menghitung rekap...</p>
                                ) : (
                                    <div className="data-table-container">
                                        <table className="data-table">
                                            <thead style={{ position: 'sticky', top: 0, zIndex: 1, background: 'white' }}>
                                                <tr>
                                                    <th>Nama Anggota</th>
                                                    <th>Bidang</th>
                                                    <th style={{ textAlign: 'center' }}>Total Sesi</th>
                                                    <th style={{ textAlign: 'center' }}>Hadir</th>
                                                    <th>Persentase</th>
                                                </tr>
                                            </thead>
                                            <tbody>
                                                {memberSummaryData.map((m: any) => (
                                                    <tr key={m.id}>
                                                        <td style={{ whiteSpace: 'nowrap' }}>
                                                            <div style={{ fontWeight: 600 }}>{m.full_name}</div>
                                                            <div style={{ fontSize: '0.75rem', color: '#94a3b8' }}>{m.role}</div>
                                                        </td>
                                                        <td style={{ fontSize: '0.8125rem', whiteSpace: 'nowrap' }}>{m.department}</td>
                                                        <td style={{ textAlign: 'center', fontWeight: 500 }}>{m.total}</td>
                                                        <td style={{ textAlign: 'center', fontWeight: 600, color: '#16a34a' }}>{m.present}</td>
                                                        <td style={{ minWidth: 140 }}>
                                                            <div style={{ display: 'flex', alignItems: 'center', gap: '0.5rem' }}>
                                                                <div className="progress-bar" style={{ flex: 1, height: 6 }}>
                                                                    <div className={`progress-bar-fill ${m.rate >= 75 ? 'success' : m.rate >= 50 ? 'warning' : 'danger'}`} style={{ width: `${m.rate}%` }} />
                                                                </div>
                                                                <span style={{ fontSize: '0.75rem', fontWeight: 700, width: 35 }}>{m.rate.toFixed(0)}%</span>
                                                            </div>
                                                        </td>
                                                    </tr>
                                                ))}
                                            </tbody>
                                        </table>
                                    </div>
                                )}
                            </div>
                            <div className="modal-footer" style={{ flexDirection: 'column', gap: '0.5rem', alignItems: 'stretch', position: 'sticky', bottom: 0, zIndex: 10, background: 'white', borderTop: '1px solid var(--color-border-primary)', padding: '1rem 1.5rem', boxShadow: '0 -4px 12px rgba(0,0,0,0.05)', flexShrink: 0 }}>
                                <button className="btn btn-primary" onClick={() => {
                                    let periodStr = 'Semua Waktu'
                                    if (summaryFilterType === 'month') {
                                        const m = ['Jan','Feb','Mar','Apr','Mei','Jun','Jul','Agu','Sep','Okt','Nov','Des'][summaryMonth]
                                        periodStr = `${m} ${summaryYear}`
                                    } else if (summaryFilterType === 'quarter') {
                                        periodStr = `Q${summaryQuarter} ${summaryYear}`
                                    }
                                    exportToPdf({ 
                                    title: 'Laporan Rekap Kehadiran Anggota CSC', 
                                    subtitle: `Periode: ${periodStr} | Dicetak pada ${new Date().toLocaleDateString('id-ID')}`,
                                    columns: [
                                        { header: 'Nama', key: 'full_name' },
                                        { header: 'Bidang', key: 'department' },
                                        { header: 'Total Sesi', key: 'total' },
                                        { header: 'Hadir', key: 'present' },
                                        { header: 'Rate (%)', key: 'rate' }
                                    ],
                                    data: memberSummaryData.map(m => ({ ...m, rate: m.rate.toFixed(1) }))
                                    })
                                }}>
                                    <FileText size={14} /> Export PDF
                                </button>
                                <button className="btn btn-secondary" onClick={() => setShowMemberSummary(false)}>Tutup</button>
                            </div>
                        </div>
                    </div>
                )}
                {/* QR Display Modal */}
                {showQR && (
                    <div className="modal-overlay" onClick={() => { setShowQR(null); setQrTab('token'); }}>
                        <div className="modal-content" onClick={e => e.stopPropagation()} style={{ maxWidth: 450, textAlign: 'center' }}>
                            <div className="modal-header">
                                <h2>QR Code Kehadiran</h2>
                                <button className="btn btn-ghost btn-icon" onClick={() => { setShowQR(null); setQrTab('token'); }}><X size={18} /></button>
                            </div>
                            <div className="modal-body" style={{ padding: '1.5rem' }}>
                                {/* QR Type Tabs */}
                                <div style={{ display: 'flex', gap: '0.5rem', marginBottom: '1.5rem', background: '#f1f5f9', padding: '0.25rem', borderRadius: '0.75rem' }}>
                                    <button 
                                        className="btn btn-sm" 
                                        style={{ flex: 1, borderRadius: '0.5rem', background: qrTab === 'token' ? 'white' : 'transparent', boxShadow: qrTab === 'token' ? '0 2px 4px rgba(0,0,0,0.05)' : 'none', color: qrTab === 'token' ? 'var(--color-brand-600)' : '#64748b', fontWeight: qrTab === 'token' ? 700 : 500 }}
                                        onClick={() => setQrTab('token')}
                                    >
                                        QR Presence
                                    </button>
                                    <button 
                                        className="btn btn-sm" 
                                        style={{ flex: 1, borderRadius: '0.5rem', background: qrTab === 'link' ? 'white' : 'transparent', boxShadow: qrTab === 'link' ? '0 2px 4px rgba(0,0,0,0.05)' : 'none', color: qrTab === 'link' ? 'var(--color-brand-600)' : '#64748b', fontWeight: qrTab === 'link' ? 700 : 500 }}
                                        onClick={() => setQrTab('link')}
                                    >
                                        QR Link Publik
                                    </button>
                                </div>

                                <div style={{ 
                                    background: 'white', 
                                    padding: '1.5rem', 
                                    borderRadius: '1.5rem', 
                                    display: 'inline-block',
                                    boxShadow: '0 10px 25px rgba(0,0,0,0.05)',
                                    marginBottom: '1rem',
                                    border: '1px solid #f1f5f9'
                                }}>
                                    <QRCodeCanvas 
                                        value={qrTab === 'token' ? showQR.qr_token : `${window.location.origin}/check-in/external?sessionId=${showQR.id}`} 
                                        size={240}
                                        level="H"
                                        includeMargin={false}
                                    />
                                </div>
                                <h3 style={{ fontWeight: 700, fontSize: '1.125rem', marginBottom: '0.5rem' }}>{showQR.title}</h3>
                                
                                {qrTab === 'token' ? (
                                    <p style={{ fontSize: '0.875rem', color: '#64748b', marginBottom: '1.5rem' }}>
                                        Anggota dapat melakukan scan pada QR ini melalui menu <strong>"Kehadiran Saya"</strong> untuk melakukan check-in otomatis.
                                    </p>
                                ) : (
                                    <p style={{ fontSize: '0.875rem', color: '#64748b', marginBottom: '1.5rem' }}>
                                        Scan dengan kamera HP untuk membuka <strong>Link Check-in Publik</strong>. Cocok untuk tamu eksternal.
                                    </p>
                                )}

                                <div style={{ display: 'flex', gap: '0.75rem' }}>
                                    <button className="btn btn-secondary" style={{ flex: 1 }} onClick={() => {
                                        const url = qrTab === 'token' ? showQR.qr_token : `${window.location.origin}/check-in/external?sessionId=${showQR.id}`;
                                        navigator.clipboard.writeText(url);
                                        alert('Link berhasil disalin!');
                                    }}>
                                        Salin Link
                                    </button>
                                    <button className="btn btn-primary" style={{ flex: 1 }} onClick={() => window.print()}>
                                        Cetak QR
                                    </button>
                                </div>
                            </div>
                        </div>
                    </div>
                )}
            </div>
        </div>
    )
}
