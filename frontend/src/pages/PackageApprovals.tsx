import { useCallback, useEffect, useMemo, useState } from 'react'
import { PackageCheck } from 'lucide-react'
import { api, apiError } from '../lib/api'
import { PageTitle, GlassCard, Pill, Spinner, EmptyState, Modal } from '../components/ui'
import { rs, datet, statusPill } from '../lib/format'

interface Plan {
  id: number
  name: string
  type: string
  bandwidth: string | null
  validity_days: number
  base_price: number | string
  selling_price: number | string
  status: 'active' | 'disabled' | 'pending' | 'rejected'
  rejection_reason: string | null
  delete_requested_at: string | null
  delete_rejection_reason: string | null
  created_at: string
  creator?: { name: string; username: string; role: string } | null
}

const TABS = [
  { key: 'pending', label: 'Pending' },
  { key: 'delete', label: 'Deletion Requests' },
  { key: 'rejected', label: 'Rejected' },
  { key: 'active', label: 'Active' },
  { key: 'disabled', label: 'Deactivated' },
  { key: 'all', label: 'All' },
] as const

const label = (s: Plan['status']) => (s === 'disabled' ? 'deactivated' : s)

// Super Admin only: accept / reject new or changed packages, and deactivate live ones.
export default function PackageApprovals() {
  const [plans, setPlans] = useState<Plan[]>([])
  const [loading, setLoading] = useState(true)
  const [tab, setTab] = useState<(typeof TABS)[number]['key']>('pending')
  const [err, setErr] = useState('')
  const [ok, setOk] = useState('')
  const [busyId, setBusyId] = useState<number | null>(null)
  const [rejecting, setRejecting] = useState<Plan | null>(null)
  const [rejectMode, setRejectMode] = useState<'package' | 'delete'>('package')
  const [reason, setReason] = useState('')

  const load = useCallback(() => {
    setLoading(true)
    api.get('/plans')
      .then((r) => setPlans(r.data?.data ?? []))
      .catch((e) => setErr(apiError(e)))
      .finally(() => setLoading(false))
  }, [])
  useEffect(() => { load() }, [load])

  const counts = useMemo(() => {
    const c: Record<string, number> = { all: plans.length }
    plans.forEach((p) => { c[p.status] = (c[p.status] || 0) + 1; if (p.delete_requested_at) c.delete = (c.delete || 0) + 1 })
    return c
  }, [plans])

  const rows = tab === 'all' ? plans : tab === 'delete' ? plans.filter((p) => !!p.delete_requested_at) : plans.filter((p) => p.status === tab)

  const act = async (p: Plan, action: 'approve' | 'deactivate' | 'reactivate' | 'approve-delete', body?: object) => {
    setErr(''); setOk(''); setBusyId(p.id)
    try {
      const r = await api.post(`/plans/${p.id}/${action}`, body ?? {})
      setOk(r.data?.message || 'Done.')
      load()
    } catch (e) {
      setErr(apiError(e))
    } finally {
      setBusyId(null)
    }
  }

  return (
    <div className="space-y-6">
      <PageTitle
        title="Package Approvals"
        subtitle="Accept or reject packages created or changed by Admins"
        icon={<PackageCheck size={22} className="text-violet-500" />}
      />

      <GlassCard className="p-4 sm:p-5">
        <div className="flex flex-wrap gap-2 mb-4">
          {TABS.map((t) => (
            <button
              key={t.key}
              onClick={() => setTab(t.key)}
              className={`px-3 py-1.5 rounded-xl text-xs font-bold border ${tab === t.key ? 'bg-[#003164] text-white border-[#003164]' : 'bg-white text-slate-600 border-slate-200'}`}
            >
              {t.label} ({counts[t.key] || 0})
            </button>
          ))}
        </div>
        {err && <div className="pill danger w-full justify-center py-2 text-xs font-semibold mb-3">{err}</div>}
        {ok && <div className="pill success w-full justify-center py-2 text-xs font-semibold mb-3">{ok}</div>}

        {loading ? <Spinner /> : rows.length === 0 ? <EmptyState title="Nothing here" subtitle="No packages in this list." /> : (
          <div className="overflow-x-auto">
            <table className="w-full text-sm">
              <thead>
                <tr className="text-left text-[11px] uppercase text-slate-500">
                  <th className="py-2">Package</th><th>Speed</th><th>Validity</th><th>Price</th><th>Created by</th><th>Status</th><th />
                </tr>
              </thead>
              <tbody>
                {rows.map((p) => (
                  <tr key={p.id} className="border-t border-slate-100 align-top">
                    <td className="py-2 font-semibold">{p.name}<div className="text-[11px] text-slate-400 font-normal">{datet(p.created_at)}</div></td>
                    <td>{p.bandwidth || '-'}</td>
                    <td>{p.validity_days} days</td>
                    <td className="tabular-nums">{rs(p.selling_price)}</td>
                    <td>{p.creator ? `${p.creator.name} (${p.creator.username})` : 'System'}</td>
                    <td>
                      <Pill tone={(statusPill[p.status] as any) || 'info'} className="capitalize">{label(p.status)}</Pill>
                      {p.status === 'rejected' && p.rejection_reason && <div className="text-[11px] text-rose-600 mt-1 max-w-[220px]">{p.rejection_reason}</div>}
                    </td>
                    <td className="text-right whitespace-nowrap">
                      {tab === 'delete' && p.delete_requested_at ? (
                        <>
                          <button disabled={busyId === p.id} className="text-xs font-bold text-rose-600 hover:underline mr-3" onClick={() => { if (confirm(`Permanently delete "${p.name}"?`)) act(p, 'approve-delete') }}>Approve deletion</button>
                          <button disabled={busyId === p.id} className="text-xs font-bold text-slate-600 hover:underline" onClick={() => { setRejectMode('delete'); setRejecting(p); setReason(''); setErr('') }}>Reject</button>
                        </>
                      ) : (<>
                      {p.status === 'pending' && (
                        <>
                          <button disabled={busyId === p.id} className="btn-primary py-1 px-3 text-xs font-bold mr-2" onClick={() => act(p, 'approve')}>Accept</button>
                          <button disabled={busyId === p.id} className="text-xs font-bold text-rose-600 hover:underline" onClick={() => { setRejectMode('package'); setRejecting(p); setReason(''); setErr('') }}>Reject</button>
                        </>
                      )}
                      {p.status === 'active' && (
                        <button disabled={busyId === p.id} className="text-xs font-bold text-rose-600 hover:underline" onClick={() => { if (confirm(`Deactivate "${p.name}"? New sales and renewals stop; current users keep it until expiry.`)) act(p, 'deactivate') }}>Deactivate</button>
                      )}
                      {p.status === 'disabled' && (
                        <button disabled={busyId === p.id} className="text-xs font-bold text-emerald-600 hover:underline" onClick={() => act(p, 'reactivate')}>Reactivate</button>
                      )}
                      </>)}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </GlassCard>

      <Modal open={!!rejecting} onClose={() => setRejecting(null)} title={`${rejectMode === 'delete' ? 'Reject deletion of' : 'Reject'} "${rejecting?.name ?? ''}"`} widthClassName="max-w-md">
        <div className="space-y-3">
          <label className="text-[11px] font-bold text-slate-500 uppercase block">Reason (shown to the Admin)</label>
          <textarea className="input w-full text-sm" rows={3} value={reason} onChange={(e) => setReason(e.target.value)} placeholder="e.g. Price is below the agreed minimum" />
          {err && <div className="pill danger w-full justify-center py-2 text-xs font-semibold">{err}</div>}
          <div className="flex justify-end gap-2">
            <button className="text-xs font-semibold text-slate-600" onClick={() => setRejecting(null)}>Cancel</button>
            <button
              className="btn-primary py-2 px-4 text-xs font-bold"
              onClick={async () => {
                if (!rejecting) return
                if (reason.trim().length < 3) { setErr('Enter a reason for the rejection.'); return }
                setBusyId(rejecting.id); setErr('')
                try {
                  await api.post(`/plans/${rejecting.id}/${rejectMode === 'delete' ? 'reject-delete' : 'reject'}`, { reason: reason.trim() })
                  setOk(rejectMode === 'delete' ? 'Deletion request rejected.' : 'Package rejected.'); setRejecting(null); load()
                } catch (e) { setErr(apiError(e)) } finally { setBusyId(null) }
              }}
            >
              {rejectMode === 'delete' ? 'Reject deletion' : 'Reject package'}
            </button>
          </div>
        </div>
      </Modal>
    </div>
  )
}
