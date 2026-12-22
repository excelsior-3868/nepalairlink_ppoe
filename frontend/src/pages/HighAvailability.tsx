import { useState } from 'react'
import { useQueryClient } from '@tanstack/react-query'
import { ShieldCheck, Loader2, Download, CheckCheck, AlertTriangle, ArrowLeftRight, Power, Snowflake, Flame } from 'lucide-react'
import { api, apiError } from '../lib/api'
import { datet } from '../lib/format'
import { PageTitle, GlassCard, Modal } from '../components/ui'
import {
  switchToLocalBlocker, takeOverBlocker, freezeBlocker, unfreezeBlocker, confirmReady,
  PHRASE_SWITCH_TO_LOCAL, PHRASE_TAKE_OVER, PHRASE_FREEZE, PHRASE_UNFREEZE,
} from '../lib/haGating'
import { useHaState } from '../lib/haState'

type Action = 'switch_to_local' | 'take_over' | 'freeze' | 'unfreeze'

const ACTIONS: Record<Action, { label: string; phrase: string }> = {
  switch_to_local: { label: 'Switch to Local server', phrase: PHRASE_SWITCH_TO_LOCAL },
  take_over: { label: 'Take over now', phrase: PHRASE_TAKE_OVER },
  freeze: { label: 'Freeze VPS', phrase: PHRASE_FREEZE },
  unfreeze: { label: 'Unfreeze VPS', phrase: PHRASE_UNFREEZE },
}

const SITE = (s: string) => (s === 'vps' ? 'VPS' : s === 'local' ? 'Local server' : 'unknown')

export default function HighAvailability() {
  const qc = useQueryClient()
  const { data, isLoading, error } = useHaState()

  const [dialog, setDialog] = useState<Action | null>(null)
  const [phrase, setPhrase] = useState('')
  const [code, setCode] = useState('')
  const [busy, setBusy] = useState(false)
  const [err, setErr] = useState('')
  const [msg, setMsg] = useState('')

  const state = data?.state ?? null
  const status = data?.status ?? null
  const switching = status?.state === 'running' && !status.stale

  const open = (a: Action) => { setDialog(a); setPhrase(''); setCode(''); setErr('') }

  const submit = async () => {
    if (!dialog) return
    setBusy(true)
    setErr('')
    try {
      await api.post('/ha/requests', { action: dialog, confirm: phrase, code })
      setDialog(null)
      setMsg(dialog === 'freeze' || dialog === 'unfreeze'
        ? 'Request sent; the VPS state updates within a minute'
        : 'Switch started; the system moves to the other server in about 5 minutes')
      qc.invalidateQueries({ queryKey: ['ha-state'] })
    } catch (e) {
      setErr(apiError(e))
    } finally {
      setBusy(false)
    }
  }

  const download = async (name: string) => {
    setErr('')
    try {
      const r = await api.get(`/ha/orphans/${encodeURIComponent(name)}`, { responseType: 'blob' })
      const url = URL.createObjectURL(r.data)
      const a = document.createElement('a')
      a.href = url
      a.download = name
      document.body.appendChild(a)
      a.click()
      a.remove()
      URL.revokeObjectURL(url)
    } catch (e) {
      setErr(apiError(e))
    }
  }

  const review = async (name: string) => {
    setErr('')
    try {
      await api.post(`/ha/orphans/${encodeURIComponent(name)}/review`)
      qc.invalidateQueries({ queryKey: ['ha-state'] })
    } catch (e) {
      setErr(apiError(e))
    }
  }

  const btn = 'inline-flex items-center gap-2 px-4 py-2 rounded-xl text-sm font-bold border cursor-pointer disabled:opacity-40 disabled:cursor-not-allowed transition-all'
  const switchBlock = state ? switchToLocalBlocker(state) : null
  const takeBlock = state ? takeOverBlocker(state) : null
  const frozen = state?.frozen === true
  const freezeBlock = state ? (frozen ? unfreezeBlocker(state) : freezeBlocker(state)) : null
  const showOrphanTools = state?.site === 'vps'

  return (
    <div className="space-y-6">
      <PageTitle title="High Availability" subtitle="Local server and VPS failover" />

      {err && !dialog && <div className="pill danger w-full justify-center py-2.5 text-xs font-semibold">{err}</div>}
      {msg && <div className="pill success w-full justify-center py-2.5 text-xs font-semibold">{msg}</div>}
      {error && !data && <div className="pill danger w-full justify-center py-2.5 text-xs font-semibold">{apiError(error)}</div>}

      {isLoading ? (
        <div className="flex justify-center py-10"><Loader2 className="animate-spin" /></div>
      ) : !state ? (
        <GlassCard className="p-5 text-sm text-slate-600 dark:text-slate-300">
          {data?.message ?? 'HA agent not installed on this server'}
        </GlassCard>
      ) : (
        <>
          {status?.stale && (
            <div className="flex items-center gap-2 rounded-xl border border-amber-200 bg-amber-50 text-amber-800 dark:border-amber-500/30 dark:bg-amber-500/10 dark:text-amber-300 px-4 py-2.5 text-xs font-semibold">
              <AlertTriangle size={14} /> Last switch status is stale
            </div>
          )}
          {switching && (
            <div className="flex items-center gap-2 rounded-xl border border-sky-200 bg-sky-50 text-sky-800 dark:border-sky-500/30 dark:bg-sky-500/10 dark:text-sky-300 px-4 py-2.5 text-xs font-semibold">
              <Loader2 size={14} className="animate-spin" /> A switch is in progress
            </div>
          )}

          <GlassCard className="p-5 space-y-2 text-sm text-slate-700 dark:text-slate-200">
            <div className="flex items-center gap-2 font-semibold text-slate-900 dark:text-white">
              <ShieldCheck size={16} className="text-sky-500" />
              Primary: {SITE(state.primary)}
              {state.since && <span className="font-normal text-slate-500 dark:text-slate-400">(since {datet(state.since)}{state.last_takeover ? `, ${state.last_takeover.reason} takeover` : ''})</span>}
            </div>
            <div>
              {state.site === 'vps' ? 'Local server' : 'VPS'}: {state.peer_role.toUpperCase()}
              {state.replication && <> · replication lag {state.replication.lag_s ?? 'unknown'} s</>}
              {' · '}tunnel {state.tunnel_up ? 'up' : 'down'}
            </div>
            <div>
              MikroTik: {state.mikrotik.reachable ? 'reachable' : 'not reachable'}
              {state.mikrotik.radius_order.length > 0 && <> · RADIUS order: {state.mikrotik.radius_order.map(SITE).join(', ')}</>}
            </div>
            {state.orphans.length > 0 && (
              <div className="pt-2 space-y-1.5">
                <div className="font-semibold text-slate-900 dark:text-white">Saved writes to review</div>
                {state.orphans.map((o) => (
                  <div key={o.name} className="flex flex-wrap items-center gap-3">
                    <code className="text-xs font-mono">{o.name}</code>
                    {o.reviewed_by ? (
                      <span className="text-xs text-emerald-600 dark:text-emerald-400">Reviewed by {o.reviewed_by}</span>
                    ) : showOrphanTools ? (
                      <>
                        <button type="button" onClick={() => download(o.name)} className="inline-flex items-center gap-1 text-xs font-semibold text-sky-600 dark:text-sky-400 hover:underline cursor-pointer">
                          <Download size={13} /> Download
                        </button>
                        <button type="button" onClick={() => review(o.name)} className={`${btn} !px-3 !py-1 !text-xs border-emerald-200 text-emerald-700 bg-emerald-50 hover:bg-emerald-100 dark:border-emerald-500/30 dark:bg-emerald-500/10 dark:text-emerald-300`}>
                          <CheckCheck size={13} /> Mark reviewed
                        </button>
                      </>
                    ) : (
                      <span className="text-xs text-slate-500">Review on the VPS</span>
                    )}
                  </div>
                ))}
              </div>
            )}
          </GlassCard>

          <GlassCard className="p-5 space-y-3">
            <div className="flex flex-wrap gap-6">
              <div className="space-y-1.5">
                <button type="button" disabled={!!switchBlock || switching} onClick={() => open('switch_to_local')}
                  className={`${btn} border-sky-200 text-sky-700 bg-sky-50 hover:bg-sky-100 dark:border-sky-500/30 dark:bg-sky-500/10 dark:text-sky-300`}>
                  <ArrowLeftRight size={15} /> Switch to Local server
                </button>
                {switchBlock && <p className="text-xs text-slate-500 dark:text-slate-400">{switchBlock}</p>}
              </div>
              <div className="space-y-1.5">
                <button type="button" disabled={!!takeBlock || switching} onClick={() => open('take_over')}
                  className={`${btn} border-rose-200 text-rose-700 bg-rose-50 hover:bg-rose-100 dark:border-rose-500/30 dark:bg-rose-500/10 dark:text-rose-300`}>
                  <Power size={15} /> Take over now
                </button>
                {takeBlock && <p className="text-xs text-slate-500 dark:text-slate-400">{takeBlock}</p>}
              </div>
            </div>
          </GlassCard>

          {state.site === 'vps' && (
            <GlassCard className="p-5 space-y-3">
              <div className="flex flex-wrap items-center gap-3">
                <h3 className="text-sm font-semibold text-slate-900 dark:text-white">Migration freeze</h3>
                {frozen && (
                  <span className="inline-flex items-center gap-1.5 rounded-full border border-sky-200 bg-sky-50 text-sky-800 dark:border-sky-500/30 dark:bg-sky-500/10 dark:text-sky-300 px-2.5 py-0.5 text-xs font-semibold">
                    <Snowflake size={12} /> Frozen{state.frozen_at ? ` since ${datet(state.frozen_at)}` : ''}
                  </span>
                )}
              </div>
              <div className="space-y-1.5">
                <button type="button" disabled={!!freezeBlock || switching} onClick={() => open(frozen ? 'unfreeze' : 'freeze')}
                  className={frozen
                    ? `${btn} border-emerald-200 text-emerald-700 bg-emerald-50 hover:bg-emerald-100 dark:border-emerald-500/30 dark:bg-emerald-500/10 dark:text-emerald-300`
                    : `${btn} border-sky-200 text-sky-700 bg-sky-50 hover:bg-sky-100 dark:border-sky-500/30 dark:bg-sky-500/10 dark:text-sky-300`}>
                  {frozen ? <Flame size={15} /> : <Snowflake size={15} />} {frozen ? 'Unfreeze VPS' : 'Freeze VPS'}
                </button>
                {freezeBlock && <p className="text-xs text-slate-500 dark:text-slate-400">{freezeBlock}</p>}
              </div>
              <p className="text-xs text-slate-500 dark:text-slate-400">Stops staff changes, jobs and OLT access on the VPS. RADIUS keeps serving subscribers.</p>
            </GlassCard>
          )}

          <GlassCard className="p-5 space-y-2">
            <h3 className="text-sm font-semibold text-slate-900 dark:text-white">History</h3>
            {(data?.history ?? []).length === 0 ? (
              <p className="text-xs text-slate-500 dark:text-slate-400">No events yet.</p>
            ) : (
              <ul className="space-y-1 text-xs font-mono text-slate-600 dark:text-slate-300">
                {[...(data?.history ?? [])].reverse().map((l, i) => <li key={i}>{l}</li>)}
              </ul>
            )}
          </GlassCard>
        </>
      )}

      <Modal open={dialog !== null} onClose={() => !busy && setDialog(null)} title={dialog ? ACTIONS[dialog].label : ''}
        icon={<ShieldCheck size={20} />} widthClassName="max-w-md">
        {dialog && (
          <form className="space-y-4" onSubmit={(e) => { e.preventDefault(); if (confirmReady(phrase, ACTIONS[dialog].phrase, code) && !busy) submit() }}>
            {err && <div className="pill danger w-full justify-center py-2 text-xs font-semibold">{err}</div>}
            <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300">
              Type <code className="font-mono">{ACTIONS[dialog].phrase}</code> to confirm
              <input value={phrase} onChange={(e) => setPhrase(e.target.value)} autoComplete="off"
                className="mt-1 w-full rounded-xl border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-800 text-sm py-2 px-3 text-slate-900 dark:text-slate-100" />
            </label>
            <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300">
              Authenticator code
              <input value={code} onChange={(e) => setCode(e.target.value.replace(/\D/g, '').slice(0, 6))} inputMode="numeric" autoComplete="one-time-code" placeholder="6 digits"
                className="mt-1 w-full rounded-xl border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-800 text-sm py-2 px-3 text-slate-900 dark:text-slate-100" />
            </label>
            <div className="flex justify-end gap-2">
              <button type="button" disabled={busy} onClick={() => setDialog(null)} className={`${btn} border-slate-200 text-slate-700 dark:border-slate-700 dark:text-slate-200`}>Cancel</button>
              <button type="submit" disabled={busy || !confirmReady(phrase, ACTIONS[dialog].phrase, code)}
                className={`${btn} border-rose-200 text-rose-700 bg-rose-50 hover:bg-rose-100 dark:border-rose-500/30 dark:bg-rose-500/10 dark:text-rose-300`}>
                {busy && <Loader2 size={14} className="animate-spin" />} Confirm
              </button>
            </div>
          </form>
        )}
      </Modal>
    </div>
  )
}
