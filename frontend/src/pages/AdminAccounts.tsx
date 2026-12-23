import { useCallback, useEffect, useState } from 'react'
import { UserPlus, Users2 } from 'lucide-react'
import { api } from '../lib/api'
import { PageTitle, GlassCard, Pill, Spinner, EmptyState } from '../components/ui'
import { rs, datet } from '../lib/format'

interface AdminRow {
  id: number
  name: string
  username: string
  email: string | null
  phone: string | null
  status: 'active' | 'disabled'
  wallet_balance: number | string
  created_at: string
}

const empty = { name: '', username: '', email: '', phone: '', password: '' }

// Super Admin only: the franchise (Admin) accounts. Admins can no longer be created any other way.
export default function AdminAccounts() {
  const [rows, setRows] = useState<AdminRow[]>([])
  const [loading, setLoading] = useState(true)
  const [form, setForm] = useState(empty)
  const [busy, setBusy] = useState(false)
  const [err, setErr] = useState('')
  const [ok, setOk] = useState('')

  const load = useCallback(() => {
    setLoading(true)
    api.get('/users', { params: { role: 'admin', per_page: 100 } })
      .then((r) => setRows(r.data?.data?.data ?? []))
      .catch(() => setRows([]))
      .finally(() => setLoading(false))
  }, [])
  useEffect(() => { load() }, [load])

  const set = (k: keyof typeof empty) => (e: React.ChangeEvent<HTMLInputElement>) => setForm({ ...form, [k]: e.target.value })

  const create = async (e: React.FormEvent) => {
    e.preventDefault()
    setErr(''); setOk(''); setBusy(true)
    try {
      const payload: Record<string, string> = { ...form }
      if (!payload.email) delete payload.email
      if (!payload.phone) delete payload.phone
      await api.post('/admins', payload)
      setOk(`Admin '${form.username}' created.`)
      setForm(empty)
      load()
    } catch (e: any) {
      const errors = e.response?.data?.errors
      setErr(errors ? Object.values(errors).flat().join(' ') : (e.response?.data?.message || 'Failed to create admin.'))
    } finally {
      setBusy(false)
    }
  }

  const toggle = async (a: AdminRow) => {
    try {
      await api.patch(`/users/${a.id}/status`, { status: a.status === 'active' ? 'disabled' : 'active' })
      load()
    } catch (e: any) {
      setErr(e.response?.data?.message || 'Failed to change status.')
    }
  }

  return (
    <div className="space-y-6">
      <PageTitle
        title="Admin Accounts"
        subtitle="Create and manage franchise Admins (Super Admin only)"
        icon={<Users2 size={22} className="text-indigo-500" />}
      />

      <GlassCard className="p-4 sm:p-5">
        <h2 className="text-base font-bold text-[#003164] flex items-center gap-2 mb-3"><UserPlus size={18} /> New Admin</h2>
        <form onSubmit={create} className="grid grid-cols-1 md:grid-cols-5 gap-3 items-end">
          <input className="input py-2 text-xs" placeholder="Full name" value={form.name} onChange={set('name')} required />
          <input className="input py-2 text-xs" placeholder="Username" value={form.username} onChange={set('username')} required />
          <input className="input py-2 text-xs" placeholder="Email (optional)" type="email" value={form.email} onChange={set('email')} />
          <input className="input py-2 text-xs" placeholder="Password (min 10, letters + numbers)" type="password" value={form.password} onChange={set('password')} required />
          <button className="btn-primary py-2 px-3 text-xs font-semibold" disabled={busy} type="submit">{busy ? 'Creating...' : 'Create Admin'}</button>
        </form>
        {err && <div className="pill danger w-full justify-center py-2 text-xs font-semibold mt-3">{err}</div>}
        {ok && <div className="pill success w-full justify-center py-2 text-xs font-semibold mt-3">{ok}</div>}
      </GlassCard>

      <GlassCard className="p-4 sm:p-5">
        {loading ? <Spinner /> : rows.length === 0 ? <EmptyState title="No admins yet" /> : (
          <div className="overflow-x-auto">
            <table className="w-full text-sm">
              <thead>
                <tr className="text-left text-[11px] uppercase text-slate-500">
                  <th className="py-2">Name</th><th>Username</th><th>Wallet</th><th>Status</th><th>Created</th><th />
                </tr>
              </thead>
              <tbody>
                {rows.map((a) => (
                  <tr key={a.id} className="border-t border-slate-100">
                    <td className="py-2 font-semibold">{a.name}</td>
                    <td>{a.username}</td>
                    <td className="tabular-nums">{rs(a.wallet_balance)}</td>
                    <td><Pill tone={a.status === 'active' ? 'success' : 'danger'}>{a.status}</Pill></td>
                    <td>{datet(a.created_at)}</td>
                    <td className="text-right">
                      <button className="text-xs font-semibold text-slate-600 hover:underline" onClick={() => toggle(a)}>
                        {a.status === 'active' ? 'Disable' : 'Enable'}
                      </button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </GlassCard>
    </div>
  )
}
