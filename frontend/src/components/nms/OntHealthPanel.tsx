import { useState, type ReactNode } from 'react'
import { Link } from 'react-router-dom'
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { motion } from 'framer-motion'
import {
  Activity, ExternalLink, Globe, MapPin, RefreshCw, Signal, Thermometer, Zap, Loader2, User,
} from 'lucide-react'
import {
  CartesianGrid, Line, LineChart, ReferenceLine, ResponsiveContainer, Tooltip, XAxis, YAxis,
} from 'recharts'
import { nmsApi, errMsg, OntHealth, OpticalHistory } from '../../lib/nmsApi'
import { useAuth } from '../../lib/auth'
import { cn } from '../../lib/nmsFormat'
import { Card, ErrorBox, Loading, StatusText } from './NmsUi'

export type Tone = 'good' | 'warn' | 'bad' | 'none'

const toneDot: Record<Tone, string> = {
  good: 'bg-emerald-600 dark:bg-emerald-400', // not bg-emerald-50x: index.css darkens [class*="bg-emerald-50"]
  warn: 'bg-amber-500',
  bad: 'bg-rose-500',
  none: 'bg-slate-400',
}

const toneText: Record<Tone, string> = {
  good: 'text-emerald-700 dark:text-emerald-400',
  warn: 'text-amber-700 dark:text-amber-400',
  bad: 'text-rose-700 dark:text-rose-400',
  none: 'text-muted-foreground',
}

// Huawei GPON class B+ receive window: weaker than -28 dBm is marginal, weaker than -30 drops; stronger than -8 overloads.
const WEAK_DBM = -28
const TOO_WEAK_DBM = -30

/** Signal rating used everywhere a dBm reading is shown (ONT page, subscriber popup). */
export function signalTone(v: number | null): [Tone, string] {
  if (v == null) return ['none', 'No reading yet']
  if (v > -8) return ['bad', 'Too strong']
  if (v < TOO_WEAK_DBM) return ['bad', 'Too weak']
  if (v < WEAK_DBM) return ['warn', 'Weak']
  return ['good', 'Good']
}

function tempTone(v: number | null): [Tone, string] {
  if (v == null) return ['none', 'No reading yet']
  if (v >= 80) return ['bad', 'Too hot']
  if (v >= 65) return ['warn', 'High']
  return ['good', 'Normal']
}

function voltTone(v: number | null): [Tone, string] {
  if (v == null) return ['none', 'No reading yet']
  if (v < 3.0 || v > 3.6) return ['warn', 'Out of range']
  return ['good', 'Normal']
}

/** Seconds as "2d 4h 33m" (or "4h 33m 10s" under a day). Negative or missing values are never shown. */
function span(sec: number | null | undefined): string {
  if (sec == null || sec < 0) return '-'
  const d = Math.floor(sec / 86400)
  const h = Math.floor((sec % 86400) / 3600)
  const m = Math.floor((sec % 3600) / 60)
  const s = Math.floor(sec % 60)
  if (d) return `${d}d ${h}h ${m}m`
  if (h) return `${h}h ${m}m ${s}s`
  return m ? `${m}m ${s}s` : `${s}s`
}

const downCauses: Record<string, string> = {
  'dying-gasp': 'Power loss (dying gasp)',
  los: 'Fibre signal lost (LOS)',
  lofi: 'Frame loss (LOFi)',
  'ont-reset': 'Restarted from the OLT',
  'deactive ont': 'Deactivated on the OLT',
}
const causeLabel = (c: string | null) => (c ? downCauses[c.toLowerCase()] ?? c : '')

function HealthCard({ icon, label, value, unit, tone, note }: {
  icon: ReactNode
  label: string
  value: ReactNode
  unit?: string
  tone: Tone
  note: ReactNode
}) {
  return (
    <motion.div
      initial={{ opacity: 0, y: 12 }}
      animate={{ opacity: 1, y: 0 }}
      transition={{ duration: 0.25 }}
      className="glass-card p-4 flex flex-col gap-1.5 min-w-0"
    >
      <span className="flex items-center gap-1.5 text-xs font-medium text-muted-foreground">
        {icon}
        {label}
      </span>
      <span className="text-2xl font-bold tracking-tight tabular-nums text-slate-900 dark:text-slate-50 truncate">
        {value}
        {unit && <span className="ml-1 text-sm font-medium text-muted-foreground">{unit}</span>}
      </span>
      <span className={cn('flex items-start gap-1.5 text-xs font-medium', toneText[tone])}>
        <span className={cn('mt-1 h-2 w-2 shrink-0 rounded-full', toneDot[tone])} />
        <span className="line-clamp-2">{note}</span>
      </span>
    </motion.div>
  )
}

const RANGES = ['6h', '24h', '7d', '30d'] as const
type Range = (typeof RANGES)[number]

function SignalChart({ oltId, ontId, rxNow, oltRxNow }: { oltId: string | number; ontId: string | number; rxNow: number | null; oltRxNow: number | null }) {
  const [range, setRange] = useState<Range>('24h')
  const hist = useQuery({
    queryKey: ['ont-optical', String(oltId), String(ontId), range],
    queryFn: async () => (await nmsApi.get<OpticalHistory>(`/olts/${oltId}/onts/${ontId}/optical?range=${range}`)).data,
    refetchInterval: 60_000,
  })
  const h = hist.data
  const long = range === '7d' || range === '30d'
  const fmtTick = (t: number) =>
    new Date(t * 1000).toLocaleString(undefined, long ? { month: 'short', day: 'numeric' } : { hour: '2-digit', minute: '2-digit' })
  const fmtFull = (t: number) => new Date(t * 1000).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' })
  const dbm = (v: number | null | undefined) => (v == null ? '-' : `${v.toFixed(1)} dBm`)
  // Y axis on 5 dB steps, always showing the -30 line with some room below it.
  const vals = (h?.points ?? []).flatMap((p) => [p.rx, p.olt_rx]).filter((v): v is number => v != null)
  const yLo = Math.min(-35, Math.floor((Math.min(...vals) - 1) / 5) * 5)
  const yHi = Math.max(-15, Math.ceil((Math.max(...vals) + 1) / 5) * 5)
  const yTicks = Array.from({ length: (yHi - yLo) / 5 + 1 }, (_, i) => yLo + i * 5)

  const rows: { key: string; label: string; dot: string; now: number | null; min: number | null; max: number | null }[] = [
    { key: 'rx', label: 'At customer', dot: 'bg-primary', now: rxNow, min: h?.summary.rx_min ?? null, max: h?.summary.rx_max ?? null },
    { key: 'olt', label: 'At OLT', dot: 'bg-emerald-600 dark:bg-emerald-400', now: oltRxNow, min: h?.summary.olt_rx_min ?? null, max: h?.summary.olt_rx_max ?? null },
  ]

  return (
    <Card
      title="Signal"
      icon={Signal}
      subtitle="Average per point; lowest and highest are the raw readings in the range"
      action={
        <div className="flex rounded-lg bg-slate-100 dark:bg-slate-800 p-0.5" role="tablist" aria-label="Signal range">
          {RANGES.map((r) => (
            <button
              key={r}
              type="button"
              role="tab"
              aria-selected={range === r}
              onClick={() => setRange(r)}
              className={cn(
                'px-3 py-1 rounded-md text-xs font-bold cursor-pointer transition-all duration-200 focus-visible:ring-2 focus-visible:ring-ring',
                range === r ? 'bg-white dark:bg-slate-700 text-primary shadow-sm' : 'text-muted-foreground hover:text-foreground',
              )}
            >
              {r}
            </button>
          ))}
        </div>
      }
    >
      <div className="p-4 space-y-4">
        <div className="space-y-2">
          {rows.map((r) => (
            <div key={r.key} className="grid grid-cols-3 sm:grid-cols-4 gap-x-2 gap-y-1 rounded-xl border border-slate-200/80 dark:border-slate-800 px-3 py-2 text-xs sm:text-sm">
              <span className="col-span-3 sm:col-span-1 flex items-center gap-2 font-bold text-slate-800 dark:text-slate-100">
                <span className={cn('h-2.5 w-2.5 shrink-0 rounded-full', r.dot)} />
                {r.label}
              </span>
              {([['Now', r.now], ['Lowest', r.min], ['Highest', r.max]] as const).map(([l, v]) => (
                <span key={l} className="flex flex-col">
                  <span className="text-[11px] text-muted-foreground">{l}</span>
                  <span className="font-bold tabular-nums text-slate-900 dark:text-slate-50">{dbm(v)}</span>
                </span>
              ))}
            </div>
          ))}
        </div>

        {hist.isLoading ? (
          <Loading />
        ) : hist.error ? (
          <ErrorBox msg={errMsg(hist.error)} />
        ) : !h || h.points.length < 2 ? (
          <p className="py-10 text-center text-sm text-muted-foreground">
            Not enough readings in this range yet. The monitor records the signal every few minutes while the ONT is online.
          </p>
        ) : (
          <div className="h-72 w-full">
            <ResponsiveContainer width="100%" height="100%">
              <LineChart data={h.points} margin={{ top: 8, right: 12, bottom: 0, left: -8 }}>
                <CartesianGrid strokeDasharray="3 3" className="text-slate-200 dark:text-slate-800" stroke="currentColor" vertical={false} />
                <XAxis
                  dataKey="t"
                  type="number"
                  scale="time"
                  domain={[h.now - h.span_s, h.now]}
                  tickFormatter={fmtTick}
                  tick={{ fontSize: 11 }}
                  className="text-muted-foreground"
                  stroke="currentColor"
                  minTickGap={40}
                />
                <YAxis
                  domain={[yLo, yHi]}
                  ticks={yTicks}
                  tickFormatter={(v: number) => `${v} dBm`}
                  tick={{ fontSize: 11 }}
                  className="text-muted-foreground"
                  stroke="currentColor"
                  width={68}
                />
                <Tooltip
                  labelFormatter={(t) => fmtFull(Number(t))}
                  formatter={(v, name) => [dbm(v as number), name === 'rx' ? 'At customer' : 'At OLT']}
                  contentStyle={{ borderRadius: 12, fontSize: 12, background: 'hsl(var(--card))', border: '1px solid hsl(var(--border))', color: 'hsl(var(--card-foreground))' }}
                />
                <ReferenceLine
                  y={WEAK_DBM}
                  className="text-amber-500"
                  stroke="currentColor"
                  strokeDasharray="6 4"
                  label={{ value: `Weak below ${WEAK_DBM}`, position: 'insideBottomRight', fontSize: 11, fill: 'currentColor' }}
                />
                <ReferenceLine
                  y={TOO_WEAK_DBM}
                  className="text-rose-500"
                  stroke="currentColor"
                  strokeDasharray="6 4"
                  label={{ value: `Too weak below ${TOO_WEAK_DBM}`, position: 'insideBottomRight', fontSize: 11, fill: 'currentColor' }}
                />
                <Line type="monotone" dataKey="rx" name="rx" className="text-primary" stroke="currentColor" strokeWidth={2} dot={false} connectNulls={false} isAnimationActive={false} />
                <Line type="monotone" dataKey="olt_rx" name="olt_rx" className="text-emerald-500" stroke="currentColor" strokeWidth={2} dot={false} connectNulls={false} isAnimationActive={false} />
              </LineChart>
            </ResponsiveContainer>
          </div>
        )}
      </div>
    </Card>
  )
}

function DetailRow({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div className="flex items-start justify-between gap-4 py-2 text-sm border-b border-slate-100 dark:border-slate-800 last:border-0">
      <span className="text-muted-foreground">{label}</span>
      <span className="font-semibold text-right text-slate-900 dark:text-slate-100 break-all">{children}</span>
    </div>
  )
}

/** One ONT's page data, shared by the ONT page and the subscriber details popup (same cache key). */
export function useOntHealth(oltId: string | number, ontId: string | number) {
  return useQuery({
    queryKey: ['ont-health', String(oltId), String(ontId)],
    queryFn: async () => (await nmsApi.get<OntHealth>(`/olts/${oltId}/onts/${ontId}`)).data,
    refetchInterval: 30_000,
  })
}

/**
 * Health of one ONT: status and uptime, WAN IP, both signals, distance, temperature, voltage, the signal chart and
 * details, with a Reload info button. `embedded` (subscriber popup) adds a link to the full ONT page.
 */
export function OntHealthPanel({ oltId, ontId, embedded = false }: { oltId: string | number; ontId: string | number; embedded?: boolean }) {
  const qc = useQueryClient()
  const { user } = useAuth()
  const canReload = user?.role === 'admin' || user?.role === 'reseller'
  const [reloadErr, setReloadErr] = useState('')
  const q = useOntHealth(oltId, ontId)

  const reload = useMutation({
    mutationFn: async () => (await nmsApi.post<OntHealth>(`/olts/${oltId}/onts/${ontId}/refresh`)).data,
    onMutate: () => setReloadErr(''),
    onSuccess: (data) => {
      qc.setQueryData(['ont-health', String(oltId), String(ontId)], data)
      qc.invalidateQueries({ queryKey: ['ont-optical', String(oltId), String(ontId)] })
    },
    onError: (e) => setReloadErr(errMsg(e)),
  })

  if (q.isLoading) return <Loading />
  if (q.error || !q.data) return <ErrorBox msg={q.error ? errMsg(q.error) : 'ONT not found.'} />
  const o = q.data
  const isHsgq = o.vendor.toLowerCase().includes('hsgq')
  const online = o.run_state === 'online'

  const [rxTone, rxNote] = signalTone(o.rx_power_dbm)
  const [oltTone, oltNote] = signalTone(o.olt_rx_power_dbm)
  const [tTone, tNote] = tempTone(o.temperature_c)
  const [vTone, vNote] = voltTone(o.voltage_v)

  let statusNote: ReactNode
  if (online) {
    statusNote = o.online_seconds != null ? `For ${span(o.online_seconds)}` : canReload && !isHsgq ? 'Since unknown: reload info' : 'Since unknown'
  } else {
    const cause = causeLabel(o.last_down_cause)
    statusNote = o.last_down_ago_s != null ? `Down ${span(o.last_down_ago_s)} ago${cause ? `, ${cause}` : ''}` : cause || 'Not responding'
  }
  const stale = (age: number | null) => (age == null ? 'never' : `${span(age)} ago`)


  return (
    <div className="space-y-4 animate-in fade-in duration-500">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <span className="text-xs text-muted-foreground">
          Signal read {stale(o.optical_age_s)} · distance and uptime read {stale(o.info_age_s)}
        </span>
        <div className="flex items-center gap-2">
          {embedded && (
            <Link
              to={`/nms/onts/${oltId}/${ontId}`}
              className="btn-secondary py-1.5 px-3 rounded-xl font-bold flex items-center gap-1.5 text-xs shadow-sm cursor-pointer"
            >
              <ExternalLink size={14} /> Open ONT page
            </Link>
          )}
          {canReload && !isHsgq && (
            <motion.button
              whileTap={{ scale: 0.95 }}
              type="button"
              disabled={reload.isPending}
              title="Read the signal, distance and uptime from the OLT now"
              className="btn-primary py-1.5 px-3 rounded-xl font-bold flex items-center gap-1.5 text-xs shadow-sm cursor-pointer disabled:opacity-60"
              onClick={() => reload.mutate()}
            >
              {reload.isPending ? <Loader2 size={14} className="animate-spin" /> : <RefreshCw size={14} />}
              Reload info
            </motion.button>
          )}
        </div>
      </div>

      {reloadErr && <ErrorBox msg={reloadErr} />}

      <div className="grid grid-cols-2 md:grid-cols-4 xl:grid-cols-7 gap-3">
        <HealthCard
          icon={<Activity size={14} />}
          label="Status"
          value={<StatusText s={o.run_state} />}
          tone={online ? 'good' : 'bad'}
          note={statusNote}
        />
        <HealthCard
          icon={<Globe size={14} />}
          label="WAN IP"
          value={<span className="text-base">{o.wan_ip || '-'}</span>}
          tone={o.wan_ip ? 'good' : 'none'}
          note={o.wan_ip ? 'PPPoE session' : o.customer_username ? 'No active session' : 'No customer linked'}
        />
        <HealthCard
          icon={<Signal size={14} />}
          label="Signal at customer"
          value={o.rx_power_dbm != null ? o.rx_power_dbm.toFixed(2) : '-'}
          unit={o.rx_power_dbm != null ? 'dBm' : undefined}
          tone={rxTone}
          note={rxNote}
        />
        <HealthCard
          icon={<Signal size={14} />}
          label="Signal at OLT"
          value={o.olt_rx_power_dbm != null ? o.olt_rx_power_dbm.toFixed(2) : '-'}
          unit={o.olt_rx_power_dbm != null ? 'dBm' : undefined}
          tone={oltTone}
          note={oltNote}
        />
        <HealthCard
          icon={<MapPin size={14} />}
          label="Distance"
          value={o.distance_m != null ? o.distance_m.toLocaleString() : '-'}
          unit={o.distance_m != null ? 'm' : undefined}
          tone="none"
          note={o.distance_m != null ? 'Fibre from the OLT' : 'Not read yet'}
        />
        <HealthCard
          icon={<Thermometer size={14} />}
          label="Temperature"
          value={o.temperature_c != null ? `${Math.round(o.temperature_c)}°C` : '-'}
          tone={tTone}
          note={tNote}
        />
        <HealthCard
          icon={<Zap size={14} />}
          label="Voltage"
          value={o.voltage_v != null ? o.voltage_v.toFixed(2) : '-'}
          unit={o.voltage_v != null ? 'V' : undefined}
          tone={vTone}
          note={vNote}
        />
      </div>

      <div className="grid grid-cols-1 gap-4 xl:grid-cols-3">
        <div className="min-w-0 xl:col-span-2">
          <SignalChart oltId={oltId} ontId={ontId} rxNow={o.rx_power_dbm} oltRxNow={o.olt_rx_power_dbm} />
        </div>
        <Card title="Details" icon={User}>
          <div className="px-5 py-2">
            <DetailRow label="Customer">{o.customer_name || o.customer_username || '-'}</DetailRow>
            <DetailRow label="Serial number"><span className="font-mono">{o.serial_number}</span></DetailRow>
            <DetailRow label="OLT">{o.olt_name}</DetailRow>
            <DetailRow label="PON port / ONT ID">{o.frame}/{o.slot}/{o.pon_port} #{o.ont_id}</DetailRow>
            {o.description && <DetailRow label="Description">{o.description}</DetailRow>}
            <DetailRow label="Config / match">{o.config_state} / {o.match_state}</DetailRow>
            <DetailRow label="Transmit power">{o.tx_power_dbm != null ? `${o.tx_power_dbm.toFixed(2)} dBm` : '-'}</DetailRow>
            <DetailRow label="Laser bias">{o.bias_ma != null ? `${o.bias_ma} mA` : '-'}</DetailRow>
            <DetailRow label="Last down cause">{causeLabel(o.last_down_cause) || '-'}</DetailRow>
            <DetailRow label="Last seen online">{stale(o.last_seen_age_s)}</DetailRow>
            <DetailRow label="Signal read">{stale(o.optical_age_s)}</DetailRow>
            <DetailRow label="Distance and uptime read">{stale(o.info_age_s)}</DetailRow>
          </div>
        </Card>
      </div>
    </div>
  )
}
