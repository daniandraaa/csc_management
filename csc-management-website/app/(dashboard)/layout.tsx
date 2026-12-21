import Sidebar from '@/components/layout/Sidebar'
import SeasonGate from '@/components/SeasonGate'

export default function DashboardLayout({
    children,
}: {
    children: React.ReactNode
}) {
    return (
        <div className="app-layout">
            <Sidebar />
            <main className="main-content">
                <SeasonGate>{children}</SeasonGate>
            </main>
        </div>
    )
}
