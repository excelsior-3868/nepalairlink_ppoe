import { FormEvent, useState } from 'react'
import { motion, AnimatePresence } from 'framer-motion'
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { AlertTriangle, Loader2, Power, Users, X } from 'lucide-react'
import { nmsApi, Device, errMsg } from '../../lib/nmsApi'
import { ErrorBox, inputCls } from './NmsUi'

// Confirms a whole-OLT restart. The NMS checks the typed name again, plus who may restart which OLT,
// and writes every attempt to the audit log.
export default function RestartOltModal({ olt, onClose }: { olt: Device; onClose: () => void }) {
  const qc = useQueryClient()
  const [typed, setTyped] = useState('')
  const [done, setDone] = useState('')
  const [confirming, setConfirming] = useState(false)

  const impact = useQuery({
    queryKey: ['olt-reboot-impact', olt.id],
    queryFn: async () =>
      (await nmsApi.get<{ onts: number; onts_online: number; customers: number; customers_online: number }>(`/olts/${olt.id}/reboot-impact`)).data,
  })
  const im = impact.data
  const isHsgq = (olt.vendor || '').toLowerCase().includes('hsgq')

  const restart = useMutation({
    mutationFn: async () =>
      (await nmsApi.post<{ ok: boolean; message: string }>(`/olts/${olt.id}/reboot`, { confirm_name: typed.trim() })).data,
    onSuccess: (d) => {
      setDone(d.message)
      qc.invalidateQueries({ queryKey: ['devices'] })
    },
  })

  const matches = typed.trim() === olt.name
  const submit = (e: FormEvent) => {
    e.preventDefault()
    if (matches && !restart.isPending) setConfirming(true)
  }

  return (
    <AnimatePresence>
      <div className="fixed inset-0 z-50 flex items-center justify-center p-4 bg-black/50 backdrop-blur-xs" onClick={(e) => e.stopPropagation()}>
        <motion.div
          initial={{ opacity: 0, scale: 0.95, y: 10 }}
          animate={{ opacity: 1, scale: 1, y: 0 }}
          exit={{ opacity: 0, scale: 0.95, y: 10 }}
          className="w-full max-w-lg overflow-hidden rounded-2xl border border-slate-200 dark:border-slate-800 bg-white dark:bg-slate-900 shadow-2xl"
        >
          <header className="flex items-center justify-between border-b border-slate-200 dark:border-slate-800 px-6 py-4 bg-slate-50/50 dark:bg-slate-900/60">
            <div className="flex items-center gap-3">
              <div className="p-2 rounded-xl bg-rose-500/10 text-rose-600 dark:text-rose-400">
                <Power size={18} />
              </div>
              <div>
                <h2 className="text-base font-bold text-slate-800 dark:text-slate-100">Restart OLT</h2>
                <p className="text-xs text-slate-500 dark:text-slate-400">{olt.name} · {olt.ip}</p>
              </div>
            </div>
            <button
              type="button"
              onClick={onClose}
              disabled={restart.isPending}
              className="p-1.5 rounded-lg text-slate-400 hover:text-slate-600 dark:hover:text-slate-200 hover:bg-slate-100 dark:hover:bg-slate-800"
            >
              <X size={18} />
            </button>
          </header>

          {done ? (
            <div className="p-6 space-y-4">
              <p className="text-sm font-semibold text-emerald-600 dark:text-emerald-400">{done}</p>
              <div className="flex justify-end">
                <button type="button" onClick={onClose} className="btn-primary py-2 px-5 rounded-xl font-bold text-sm">
                  Close
                </button>
              </div>
            </div>
          ) : (
            <form onSubmit={submit} className="p-6 space-y-4">
              <div className="flex gap-3 rounded-xl border border-rose-500/30 bg-rose-500/5 p-4 text-sm text-slate-700 dark:text-slate-200">
                <AlertTriangle size={18} className="shrink-0 text-rose-600 dark:text-rose-400 mt-0.5" />
                <div className="space-y-1.5">
                  <p className="font-bold">Every customer on this OLT will go offline.</p>
                  <p className="text-xs text-slate-600 dark:text-slate-400">
                    The OLT takes about 5 minutes to boot and bring the ONTs back.
                    {isHsgq
                      ? ' HSGQ OLTs restart as they are; the NMS does not change their configuration.'
                      : ' The running configuration is saved first; if the save fails the OLT is not restarted.'}{' '}
                    This action is recorded in the audit log.
                  </p>
                </div>
              </div>

              <div className="rounded-xl border border-slate-200 dark:border-slate-800 p-4">
                <div className="flex items-center gap-2 text-xs font-bold uppercase tracking-wide text-slate-500 dark:text-slate-400 mb-3">
                  <Users size={14} /> Users who will be disconnected
                </div>
                {impact.isLoading ? (
                  <p className="text-xs text-slate-500 flex items-center gap-2"><Loader2 size={14} className="animate-spin" /> Counting…</p>
                ) : impact.error ? (
                  <ErrorBox msg={errMsg(impact.error)} />
                ) : im ? (
                  <div className="grid grid-cols-2 gap-3">
                    <div>
                      <p className="text-2xl font-bold tabular-nums text-rose-600 dark:text-rose-400">{im.onts_online.toLocaleString()}</p>
                      <p className="text-xs text-slate-500 dark:text-slate-400">ONTs online now (of {im.onts.toLocaleString()} on this OLT)</p>
                    </div>
                    <div>
                      <p className="text-2xl font-bold tabular-nums text-rose-600 dark:text-rose-400">{im.customers_online.toLocaleString()}</p>
                      <p className="text-xs text-slate-500 dark:text-slate-400">Billing customers online now (of {im.customers.toLocaleString()} linked)</p>
                    </div>
                  </div>
                ) : null}
                <p className="mt-3 text-[11px] text-slate-400">Counts cover every reseller on this OLT: a restart drops them all.</p>
              </div>

              <label className="block space-y-1.5">
                <span className="text-xs font-semibold text-slate-600 dark:text-slate-300">
                  Type <span className="font-mono font-bold text-slate-800 dark:text-slate-100">{olt.name}</span> to confirm
                </span>
                <input className={inputCls} value={typed} onChange={(e) => { setTyped(e.target.value); setConfirming(false) }} autoFocus autoComplete="off" disabled={restart.isPending} />
              </label>

              {restart.error && <ErrorBox msg={errMsg(restart.error)} />}

              {confirming ? (
                <div className="rounded-xl border border-rose-500/40 bg-rose-500/10 p-4 space-y-3">
                  <p className="text-sm font-bold text-rose-700 dark:text-rose-300">
                    Are you sure? {im ? `${im.onts_online.toLocaleString()} online ONTs` : 'Every ONT'} on {olt.name} will be disconnected for about 5 minutes.
                  </p>
                  <div className="flex items-center justify-end gap-3">
                    <button type="button" onClick={() => setConfirming(false)} disabled={restart.isPending} className="btn-secondary py-2 px-4 rounded-xl font-bold text-sm">
                      No, go back
                    </button>
                    <button
                      type="button"
                      onClick={() => restart.mutate()}
                      disabled={restart.isPending}
                      className="py-2 px-5 rounded-xl font-bold text-sm flex items-center gap-2 text-white bg-rose-600 hover:bg-rose-700 disabled:opacity-50"
                    >
                      {restart.isPending ? <Loader2 size={16} className="animate-spin" /> : <Power size={16} />}
                      {restart.isPending ? 'Restarting…' : 'Yes, restart now'}
                    </button>
                  </div>
                </div>
              ) : (
              <div className="flex items-center justify-end gap-3 pt-2">
                <button type="button" onClick={onClose} disabled={restart.isPending} className="btn-secondary py-2 px-4 rounded-xl font-bold text-sm">
                  Cancel
                </button>
                <button
                  type="submit"
                  disabled={!matches}
                  className="py-2 px-5 rounded-xl font-bold text-sm flex items-center gap-2 text-white bg-rose-600 hover:bg-rose-700 disabled:opacity-50 disabled:cursor-not-allowed"
                >
                  <Power size={16} /> Restart OLT
                </button>
              </div>
              )}
            </form>
          )}
        </motion.div>
      </div>
    </AnimatePresence>
  )
}
