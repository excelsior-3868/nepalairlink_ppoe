import { useEffect, useState } from 'react'
import { Search, UserCog } from 'lucide-react'
import { api, apiError } from '../lib/api'
import { useAuth } from '../lib/auth'
import { Modal, Spinner } from './ui'

interface Row { id: number; name: string; username: string; role: string; phone?: string | null; status: string }

export default function ImpersonateModal({ open, onClose }: { open: boolean; onClose: () => void }) {
  const { impersonate } = useAuth()
  const [q, setQ] = useState('')
  const [rows, setRows] = useState<Row[]>([])
  const [loading, setLoading] = useState(false)
  const [err, setErr] = useState('')
  const [busyId, setBusyId] = useState<number | null>(null)

  useEffect(() => {
    if (!open) return
    setLoading(true)
    const t = setTimeout(() => {
      api.get('/users', { params: { search: q || undefined, per_page: 30 } })
        .then((r) => {
          const d = r.data.data
          setRows(((Array.isArray(d) ? d : d?.data) || []).filter((u: Row) => u.role !== 'admin' && u.status === 'active'))
        })
        .catch((e) => setErr(apiError(e)))
        .finally(() => setLoading(false))
    }, 250)
    return () => clearTimeout(t)
  }, [open, q])

  const go = async (u: Row) => {
    setBusyId(u.id); setErr('')
    try { await impersonate(u.id); onClose() } catch (e) { setErr(apiError(e)) } finally { setBusyId(null) }
  }

  return (
    <Modal open={open} onClose={onClose} title="Impersonate as"
      subtitle="See the portal exactly as this person sees it. Your own session is kept — use “Return to admin” in the banner to come back."
      icon={<UserCog size={22} />} widthClassName="max-w-lg">
      <div className="space-y-3">
        <div className="relative">
          <Search size={15} className="absolute left-3 top-1/2 -translate-y-1/2 text-slate-400" />
          <input autoFocus value={q} onChange={(e) => setQ(e.target.value)} placeholder="Search by name, username or mobile"
            className="w-full pl-9 pr-3 py-2.5 rounded-xl text-sm bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 text-slate-800 dark:text-slate-100 focus:outline-none focus:ring-2 focus:ring-blue-500/30" />
        </div>
        {err && <p className="text-xs text-rose-600">{err}</p>}
        {loading ? <Spinner /> : rows.length === 0 ? (
          <p className="text-xs text-slate-400 italic">No matching users.</p>
        ) : (
          <ul className="divide-y divide-slate-100 dark:divide-slate-800 max-h-80 overflow-y-auto">
            {rows.map((u) => (
              <li key={u.id}>
                <button type="button" disabled={busyId !== null} onClick={() => go(u)}
                  className="w-full text-left py-2.5 px-1 hover:bg-slate-50 dark:hover:bg-slate-800/60 rounded-lg cursor-pointer disabled:opacity-60">
                  <p className="text-sm font-semibold text-slate-800 dark:text-slate-100">{busyId === u.id ? 'Switching…' : u.name}</p>
                  <div className="flex gap-1.5 mt-1 text-[10px] font-mono text-slate-500">
                    <span className="px-1.5 rounded-full border border-slate-300 dark:border-slate-600 capitalize">{u.role}</span>
                    <span className="px-1.5 rounded-full border border-slate-300 dark:border-slate-600">{u.username}</span>
                    {u.phone && <span className="px-1.5 rounded-full border border-slate-300 dark:border-slate-600">{u.phone}</span>}
                  </div>
                </button>
              </li>
            ))}
          </ul>
        )}
      </div>
    </Modal>
  )
}
