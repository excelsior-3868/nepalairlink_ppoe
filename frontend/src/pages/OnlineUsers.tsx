import { useState, useEffect, useMemo } from 'react'
import { motion } from 'framer-motion'
import { Wifi, RefreshCw, Power, RotateCcw, Search, Database, Clock, Laptop, ShieldAlert, CheckCircle2, AlertTriangle, Activity, Router, Users, Server } from 'lucide-react'
import { api } from '../lib/api'
import { nmsApi, Olt, errMsg } from '../lib/nmsApi'
import { useAuth } from '../lib/auth'
import { useBranding } from '../lib/branding'
import { formatBytes, gb, num, date, datet } from '../lib/format'
import { GlassCard, PageTitle, Spinner, EmptyState, StatCard, Pagination, CustomSelect, ConfirmModal } from '../components/ui'
import { LiveUsageGraphModal } from '../components/LiveUsageGraphModal'
import SubscriberDetailModal from '../components/SubscriberDetailModal'
import { SessionStatusBadge } from '../components/SessionStatusBadge'

interface OnlineSession {
  radacctid: number
  voucher_id?: number
  pppoe_customer_id?: number
  connection_type?: 'hotspot' | 'pppoe'
  username: string
  cpe_serial_number?: string | null
  onu_serial_number?: string | null
  ont_rx_power?: number | null
  ont_olt_name?: string | null
  ont_olt_id?: number | null
  ont_inventory_id?: number | null
  ont_name?: string | null
  ont_optical_updated_at?: string | null
  ip_address?: string
  mac_address?: string
  nas_ip?: string
  nas_name?: string
  start_time?: string
  session_time?: number
  input_bytes?: number
  output_bytes?: number
  total_bytes?: number
  voucher_code?: string
  customer_username?: string
  price?: number
  voucher_status?: string
  is_stale_session?: boolean
  is_walled_garden?: boolean
  plan_name?: string
  package_type?: string
  reseller_username?: string
  reseller_name?: string
  seller_username?: string
  seller_name?: string
}

interface OnlineSummary {
  total: number
  hotspot: number
  pppoe: number
  stale: number
  walled_garden?: number
  unique_nas: number
  unique_olt?: number
  volume_bytes: number
  hotspot_volume_bytes: number
  pppoe_volume_bytes: number
}

interface OnlineFacets {
  nas: { ip: string; name: string; count: number }[]
  olt: { name: string; count: number }[]
  olt_unassigned: number
}

const emptySummary: OnlineSummary = {
  total: 0, hotspot: 0, pppoe: 0, stale: 0, unique_nas: 0, unique_olt: 0,
  volume_bytes: 0, hotspot_volume_bytes: 0, pppoe_volume_bytes: 0,
}

export default function OnlineUsers() {
  const { user } = useAuth()
  const pppoeOnly = useBranding().branding.pppoe_only
  const isSeller = user?.role === 'seller'

  const [sessions, setSessions] = useState<OnlineSession[]>([])
  const [pageInfo, setPageInfo] = useState<{ current_page: number; last_page: number; per_page: number; total: number; from: number; to: number } | null>(null)
  const [summary, setSummary] = useState<OnlineSummary>(emptySummary)
  const [facets, setFacets] = useState<OnlineFacets>({ nas: [], olt: [], olt_unassigned: 0 })
  const [oltList, setOltList] = useState<Olt[]>([])
  const [loading, setLoading] = useState(true)
  const [detailCustomerId, setDetailCustomerId] = useState<number | null>(null)
  const [search, setSearch] = useState('')
  const [typeFilter, setTypeFilter] = useState<'all' | 'hotspot' | 'pppoe' | 'walled'>('all')
  const [nasFilter, setNasFilter] = useState('all')
  const [oltFilter, setOltFilter] = useState('all')
  const [disconnecting, setDisconnecting] = useState<string | null>(null)
  const [msg, setMsg] = useState<{ ok: boolean; text: string } | null>(null)
  const [confirmDisconnect, setConfirmDisconnect] = useState<{ open: boolean; username: string | null; label: string | null }>({ open: false, username: null, label: null })
  const [restartingId, setRestartingId] = useState<number | null>(null)
  const [confirmRestart, setConfirmRestart] = useState<{ open: boolean; oltId: number | null; ontId: number | null; label: string | null }>({ open: false, oltId: null, ontId: null, label: null })
  const [selectedForUsage, setSelectedForUsage] = useState<OnlineSession | null>(null)
  const [page, setPage] = useState(1)
  const [perPage, setPerPage] = useState(10)

  const perPageOptions = [
    { value: 10, label: '10 / Page' },
    { value: 25, label: '25 / Page' },
    { value: 50, label: '50 / Page' },
    { value: 100, label: '100 / Page' },
  ]

  // Dropdown options come from the server: the page only holds one slice of
  // the live sessions, so counting them here would show partial numbers.
  const nasOptions = useMemo(() => {
    const list = facets.nas.map((item) => ({
      value: item.ip,
      label: item.name,
      keywords: `${item.name} ${item.ip}`,
      badge: <span className="text-[10px] text-slate-400 tabular-nums font-mono">{item.count}</span>,
    }))
    return [{ value: 'all', label: 'All Gateways' }, ...list]
  }, [facets])

  const oltOptions = useMemo(() => {
    const list = facets.olt.map((item) => ({
      value: item.name,
      label: item.name,
      keywords: item.name,
      badge: <span className="text-[10px] text-slate-400 tabular-nums font-mono">{item.count}</span>,
    }))
    const opts = [{ value: 'all', label: 'All OLTs' }, ...list]
    if (facets.olt_unassigned > 0 && facets.olt.length > 0) {
      opts.push({
        value: 'none',
        label: 'No OLT Attached',
        keywords: 'none unassigned without olt',
        badge: <span className="text-[10px] text-slate-400 tabular-nums font-mono">{facets.olt_unassigned}</span>,
      })
    }
    return opts
  }, [facets])

  const fetchOnlineUsers = async () => {
    setLoading(true)
    try {
      // Paging, type/NAS/OLT filtering and the summary all happen on the
      // server; the browser only ever holds the visible page.
      // 'walled' lists walled-garden sessions (expired accounts limited to the
      // payment page); every other tab lists online sessions only.
      const walled = !isSeller && typeFilter === 'walled'
      const serverType = pppoeOnly ? 'pppoe' : isSeller || typeFilter === 'all' || walled ? undefined : typeFilter
      const res = await api.get('/radius/online-users', {
        params: {
          search: search || undefined,
          page,
          per_page: perPage,
          type: serverType,
          walled: walled ? 1 : undefined,
          nas: nasFilter === 'all' ? undefined : nasFilter,
          olt: oltFilter === 'all' ? undefined : oltFilter,
        },
      })
      if (res.data?.success) {
        const d = res.data.data
        setSessions(d?.sessions || [])
        setPageInfo(d?.pagination || null)
        // Sessions drop off between polls; step back if this page no longer exists.
        if (d?.pagination && page > d.pagination.last_page) setPage(Math.max(1, d.pagination.last_page))
        setSummary(d?.summary || emptySummary)
        setFacets(d?.facets || { nas: [], olt: [], olt_unassigned: 0 })
      }
    } catch {
      // Handle error gracefully
    } finally {
      setLoading(false)
    }
  }

  useEffect(() => {
    fetchOnlineUsers()
    const interval = setInterval(fetchOnlineUsers, 10000)
    return () => clearInterval(interval)
  }, [search, page, perPage, typeFilter, nasFilter, oltFilter, pppoeOnly, isSeller])

  useEffect(() => {
    if (!isSeller) {
      nmsApi
        .get<Olt[]>('/olts')
        .then((res) => {
          if (Array.isArray(res.data)) {
            setOltList(res.data)
          }
        })
        .catch(() => {
          // Gracefully fallback to facet OLT count if NMS is unavailable
        })
    }
  }, [isSeller])

  useEffect(() => {
    setPage(1)
  }, [search, typeFilter, nasFilter, oltFilter])

  useEffect(() => {
    const timer = setInterval(() => {
      setSessions((prev) =>
        prev.map((s) => ({
          ...s,
          session_time: (Number(s.session_time) || 0) + 1,
        }))
      )
    }, 1000)
    return () => clearInterval(timer)
  }, [])

  const handleDisconnect = async (username: string) => {
    setDisconnecting(username)
    setMsg(null)
    try {
      // The API reports what the router actually answered — a 422 means no CoA
      // packet landed, so don't claim success on its behalf.
      const res = await api.post('/radius/disconnect-user', { username })
      setMsg({ ok: true, text: res.data?.message || `Disconnected ${username}.` })
      await fetchOnlineUsers()
    } catch (e: any) {
      setMsg({ ok: false, text: e.response?.data?.message || `Failed to disconnect ${username}.` })
    } finally {
      setDisconnecting(null)
    }
  }

  const handleRestartCpe = async (oltId: number, ontId: number, label: string) => {
    setRestartingId(ontId)
    setMsg(null)
    try {
      // Reboots the ONT through the OLT (NMS). The NMS enforces a 60s cooldown per ONT.
      const res = await nmsApi.post(`/olts/${oltId}/onts/${ontId}/reboot`)
      setMsg({ ok: true, text: res.data?.message || `Restart command sent to ${label}.` })
    } catch (e) {
      setMsg({ ok: false, text: errMsg(e) })
    } finally {
      setRestartingId(null)
      setConfirmRestart({ open: false, oltId: null, ontId: null, label: null })
    }
  }

  const formatDuration = (val?: number | string) => {
    const rawSec = Number(val) || 0
    if (rawSec <= 0) return 'Just now'
    const seconds = rawSec > 1e8 ? Math.floor(rawSec / 1000) : rawSec
    const h = Math.floor(seconds / 3600)
    const m = Math.floor((seconds % 3600) / 60)
    const s = seconds % 60
    if (h > 0) return `${h}h ${m}m ${s}s`
    if (m > 0) return `${m}m ${s}s`
    return `${s}s`
  }

  // Hotspot and PPPoE share one radacct feed; the server separates and pages it.
  const hotspotCount = summary.hotspot
  const pppoeCount = summary.pppoe
  const pagedSessions = sessions
  const totalItems = pageInfo?.total ?? 0
  const pageMeta = pageInfo ?? { current_page: 1, last_page: 1, per_page: perPage, total: 0, from: 0, to: 0 }

  // Summary cards describe every live session, not the tab-filtered slice —
  // the Hotspot/PPPoE tabs scope the table below, not the totals above it.
  const totalVolumeBytes = summary.volume_bytes
  const hotspotVolumeBytes = summary.hotspot_volume_bytes
  const pppoeVolumeBytes = summary.pppoe_volume_bytes
  const uniqueNasDevices = summary.unique_nas
  const uniqueOlts = summary.unique_olt ?? facets.olt.length
  const totalOlts = oltList.length > 0 ? oltList.length : uniqueOlts

  // Sessions whose owning account isn't 'active' and that aren't in the walled
  // garden shouldn't exist: either the suspend/expire→disconnect pipeline hasn't
  // caught up yet, or its CoA kick failed/was skipped (unregistered NAS).
  // Walled-garden sessions are expected and are not counted here.
  const staleCount = summary.stale

  const walledTab = { key: 'walled' as const, label: 'Walled garden', count: summary.walled_garden ?? 0 }
  const typeTabs: { key: 'all' | 'hotspot' | 'pppoe' | 'walled'; label: string; count: number }[] = pppoeOnly
    ? [{ key: 'all', label: 'Online', count: summary.total }, walledTab]
    : [
        { key: 'all', label: 'All', count: summary.total },
        { key: 'hotspot', label: 'Hotspot', count: hotspotCount },
        { key: 'pppoe', label: 'PPPoE', count: pppoeCount },
        walledTab,
      ]

  return (
    <div className="space-y-6">
      <PageTitle
        title="Online Customers"
        subtitle={isSeller ? "Live RADIUS sessions for hotspot vouchers" : "Live RADIUS sessions across hotspot vouchers and PPPoE subscribers"}
        icon={<Wifi size={22} className="text-cyan-500" />}
        action={
          <button
            onClick={fetchOnlineUsers}
            disabled={loading}
            className="btn-ghost flex items-center gap-2 text-xs font-bold"
          >
            <RefreshCw size={14} className={loading ? 'animate-spin' : ''} />
            <span>Refresh List</span>
          </button>
        }
      />

      {/* Top Stat Summary Cards */}
      <div className={`grid grid-cols-1 sm:grid-cols-2 gap-4 ${
        ({ 3: 'lg:grid-cols-3', 4: 'lg:grid-cols-4', 5: 'lg:grid-cols-5' } as Record<number, string>)[
          3 + (pppoeOnly ? 0 : 1) + (isSeller ? 0 : 1)
        ]
      }`}>
        <StatCard
          label="Live Online Customers"
          value={
            <span className="flex items-center gap-2 text-cyan-600">
              <span className="relative flex h-3 w-3">
                <span className="animate-ping absolute inline-flex h-full w-full rounded-full bg-emerald-400 opacity-75"></span>
                <span className="relative inline-flex rounded-full h-3 w-3 bg-emerald-500"></span>
              </span>
              {num(summary.total)}
            </span>
          }
          icon={<Users size={22} />}
          iconColorClass="text-cyan-600 bg-cyan-50 border border-cyan-100/50"
        />
        {!pppoeOnly && (
        <StatCard
            label="Hotspot Users Online"
            value={<span className="text-sky-600">{num(hotspotCount)}</span>}
            sub={`${formatBytes(hotspotVolumeBytes)} consumed`}
            icon={<Wifi size={22} />}
            iconColorClass="text-sky-600 bg-sky-50 border border-sky-100/50"
          />
        )}
        {!isSeller && (
          <StatCard
            label="Active OLTs"
            value={<span className="text-indigo-600">{num(uniqueOlts || totalOlts)}</span>}
            sub={
              totalOlts > 0 && uniqueOlts > 0 && totalOlts !== uniqueOlts
                ? `${num(uniqueOlts)} Active · ${num(totalOlts)} Total`
                : totalOlts > 0
                ? `${num(totalOlts)} Configured OLT${totalOlts === 1 ? '' : 's'}`
                : undefined
            }
            icon={<Server size={22} />}
            iconColorClass="text-indigo-600 bg-indigo-50 border border-indigo-100/50"
          />
        )}
        <StatCard
          label="Total Bandwidth Consumed"
          value={<span className="text-purple-600">{formatBytes(totalVolumeBytes)}</span>}
          icon={<Database size={22} />}
          iconColorClass="text-purple-600 bg-purple-50 border border-purple-100/50"
        />
        <StatCard
          label="Active Gateways"
          value={<span className="text-emerald-600">{num(uniqueNasDevices)}</span>}
          icon={<Router size={22} />}
          iconColorClass="text-emerald-600 bg-emerald-50 border border-emerald-100/50"
        />
      </div>

      {msg && (
        <div
          className={`p-3 text-xs font-medium rounded-2xl border flex items-start gap-2 ${
            msg.ok
              ? 'bg-emerald-50 border-emerald-200 text-emerald-700'
              : 'bg-rose-50 border-rose-200 text-rose-700'
          }`}
        >
          {msg.ok ? <CheckCircle2 size={15} className="shrink-0 mt-px" /> : <AlertTriangle size={15} className="shrink-0 mt-px" />}
          <span>{msg.text}</span>
        </div>
      )}

      {staleCount > 0 && (
        <div className="p-3 text-xs font-medium rounded-2xl border flex items-start gap-2 bg-rose-50 border-rose-200 text-rose-700 dark:bg-rose-950/30 dark:border-rose-900 dark:text-rose-300">
          <ShieldAlert size={15} className="shrink-0 mt-px" />
          <span>
            {staleCount} session{staleCount > 1 ? 's are' : ' is'} still online with normal access for an account that is not active.
            Look for the red status badge below and disconnect it if the router hasn't dropped it yet.
          </span>
        </div>
      )}

      {/* Main Table Card */}
      <GlassCard className="!p-0 overflow-hidden">
        <div className="p-4 border-b border-slate-100 flex items-center justify-between flex-wrap gap-3">
          <div>
            <h3 className="font-extrabold text-slate-800 text-sm">Active Online Sessions</h3>
            <p className="text-xs text-slate-400">
              {isSeller
                ? 'Hotspot voucher sessions, live from RADIUS accounting'
                : 'Hotspot voucher and PPPoE subscriber sessions, live from RADIUS accounting'}
            </p>
            {!isSeller && (
              <div className="flex items-center gap-1.5 mt-2.5">
                {typeTabs.map((t) => (
                  <button
                    key={t.key}
                    onClick={() => {
                      setTypeFilter(t.key)
                      setPage(1)
                    }}
                    className={`px-2.5 py-1 rounded-lg text-[11px] font-bold border transition-all ${
                      typeFilter === t.key
                        ? 'bg-cyan-50 border-cyan-200 text-cyan-700'
                        : 'bg-white border-slate-200 text-slate-500 hover:bg-slate-50'
                    }`}
                  >
                    {t.label} <span className="tabular-nums opacity-70">({t.count})</span>
                  </button>
                ))}
              </div>
            )}
          </div>

          <div className="flex items-center gap-2 flex-wrap">
            <div className="relative w-44 sm:w-56 shrink-0">
              <Search size={14} className="absolute left-3 top-1/2 -translate-y-1/2 text-slate-400" />
              <input
                type="text"
                placeholder="Search online sessions..."
                value={search}
                onChange={(e) => {
                  setSearch(e.target.value)
                  setPage(1)
                }}
                className="w-full text-xs pl-8 pr-3 py-2 rounded-xl border border-slate-200 bg-white focus:outline-none focus:border-cyan-500 shadow-xs"
              />
            </div>
            <div className="w-auto min-w-[12rem] shrink-0">
              <CustomSelect
                className="w-auto !min-w-fit"
                buttonClassName="!py-2 !px-3.5 !rounded-xl !text-xs !shadow-xs !border-slate-200 !whitespace-nowrap"
                options={nasOptions}
                value={nasFilter}
                onChange={(val) => {
                  setNasFilter(String(val))
                  setPage(1)
                }}
                truncateLabel={false}
                searchable={nasOptions.length > 5}
              />
            </div>
            {oltOptions.length > 1 && (
              <div className="w-auto min-w-[15rem] max-w-full shrink-0">
                <CustomSelect
                  className="w-auto !min-w-fit"
                  buttonClassName="!py-2 !px-3.5 !rounded-xl !text-xs !shadow-xs !border-slate-200 !whitespace-nowrap font-medium"
                  options={oltOptions}
                  value={oltFilter}
                  onChange={(val) => {
                    setOltFilter(String(val))
                    setPage(1)
                  }}
                  truncateLabel={false}
                  searchable={oltOptions.length > 5}
                />
              </div>
            )}
            <div className="w-28 shrink-0">
              <CustomSelect
                className="w-full !min-w-0"
                buttonClassName="!py-2 !px-3 !rounded-xl !text-xs !shadow-xs !border-slate-200"
                options={perPageOptions}
                value={perPage}
                onChange={(val) => {
                  setPerPage(Number(val))
                  setPage(1)
                }}
                searchable={false}
              />
            </div>
            <button
              onClick={fetchOnlineUsers}
              disabled={loading}
              className="px-3.5 py-2 rounded-xl border border-slate-200 bg-white hover:bg-slate-50 text-slate-700 font-extrabold text-xs shadow-xs transition-all flex items-center gap-1.5 shrink-0 cursor-pointer"
              title="Refresh Connected Since & Data Volume"
            >
              <RefreshCw size={14} className={loading ? 'animate-spin text-cyan-600' : 'text-slate-500'} />
              <span>Refresh</span>
            </button>
          </div>
        </div>

        <div className="overflow-x-auto">
          {loading && sessions.length === 0 ? (
            <div className="py-16"><Spinner /></div>
          ) : (
            <table className="w-full">
              <thead>
                <tr>
                  <th>Username / Voucher</th>
                  <th>CPE & Optical Signal</th>
                  <th>IP & MAC Address</th>
                  <th>Connected Via</th>
                  <th>Internet Plan</th>
                  <th>Connected Since</th>
                  <th>Data Volume</th>
                  <th>Reseller/OLT</th>
                  {!isSeller && <th>Action</th>}
                </tr>
              </thead>
              <tbody>
                {pagedSessions.map((s) => (
                  <motion.tr
                    key={s.radacctid}
                    initial={{ opacity: 0 }}
                    animate={{ opacity: 1 }}
                    onClick={() => { if (s.pppoe_customer_id) setDetailCustomerId(s.pppoe_customer_id) }}
                    title={s.pppoe_customer_id ? 'Click to view subscriber details' : undefined}
                    className={`hover:bg-slate-50/70 ${s.pppoe_customer_id ? 'cursor-pointer' : ''}`}
                  >
                    <td className="font-semibold text-slate-800">
                      <div className="flex items-center gap-1.5">
                        {s.is_walled_garden || s.is_stale_session ? (
                          <span className={`inline-flex rounded-full h-2 w-2 shrink-0 ${s.is_walled_garden ? 'bg-sky-500' : 'bg-rose-500'}`} />
                        ) : (
                          <span className="relative flex h-2 w-2">
                            <span className="animate-ping absolute inline-flex h-full w-full rounded-full bg-emerald-400 opacity-75"></span>
                            <span className="relative inline-flex rounded-full h-2 w-2 bg-emerald-500"></span>
                          </span>
                        )}
                        <span>{s.voucher_code || s.username}</span>
                        <SessionStatusBadge s={s} />
                      </div>
                      {s.customer_username && (
                        <div className="text-xs text-slate-400 font-mono">User: {s.customer_username}</div>
                      )}
                    </td>
                    <td>
                      {s.cpe_serial_number || s.onu_serial_number ? (
                        <div className="flex flex-col gap-1 items-start">
                          <span className="font-mono text-xs font-semibold text-slate-700 dark:text-slate-200">
                            {s.cpe_serial_number || s.onu_serial_number}
                          </span>
                          {s.connection_type === 'pppoe' ? (
                            s.ont_rx_power != null ? (
                              <div
                                className="flex items-center gap-1.5"
                                title={`ONT Optical Signal (Rx): ${s.ont_rx_power.toFixed(2)} dBm${
                                  s.ont_optical_updated_at ? ` • Updated: ${datet(s.ont_optical_updated_at)}` : ''
                                }${
                                  s.ont_rx_power >= -24.0
                                    ? ' (Optimal Signal Quality)'
                                    : s.ont_rx_power >= -27.0
                                    ? ' (Acceptable / Fair Signal)'
                                    : ' (High Optical Loss / Critical)'
                                }`}
                              >
                                <span
                                  className={`inline-flex items-center gap-1.5 px-2 py-0.5 rounded-full font-mono text-[11px] font-bold border transition-colors shadow-2xs ${
                                    s.ont_rx_power >= -24.0
                                      ? 'bg-emerald-50 text-emerald-700 border-emerald-200 dark:bg-emerald-950/40 dark:text-emerald-300 dark:border-emerald-800'
                                      : s.ont_rx_power >= -27.0
                                      ? 'bg-amber-50 text-amber-700 border-amber-200 dark:bg-amber-950/40 dark:text-amber-300 dark:border-amber-800'
                                      : 'bg-rose-50 text-rose-700 border-rose-200 dark:bg-rose-950/40 dark:text-rose-300 dark:border-rose-800'
                                  }`}
                                >
                                  <span
                                    className={`w-1.5 h-1.5 rounded-full shrink-0 ${
                                      s.ont_rx_power >= -24.0
                                        ? 'bg-emerald-500'
                                        : s.ont_rx_power >= -27.0
                                        ? 'bg-amber-500'
                                        : 'bg-rose-500 animate-ping'
                                    }`}
                                  />
                                  <span>{s.ont_rx_power.toFixed(2)} dBm</span>
                                </span>
                              </div>
                            ) : (
                              <span
                                className="inline-flex items-center px-1.5 py-0.5 rounded text-[10px] font-mono text-slate-400 bg-slate-50 dark:bg-slate-800/50 border border-slate-200 dark:border-slate-700"
                                title="Signal power will appear after OLT optical synchronization"
                              >
                                Pending Sync
                              </span>
                            )
                          ) : null}
                        </div>
                      ) : (
                        <span className="text-xs text-slate-400 font-mono">—</span>
                      )}
                    </td>
                    <td className="font-mono text-xs">
                      <div className="flex flex-col gap-0.5">
                        <div>
                          {s.ip_address && /^\d{1,3}(\.\d{1,3}){3}$/.test(s.ip_address) ? (
                            <a
                              href={`http://${s.ip_address}`}
                              target="_blank"
                              rel="noopener noreferrer"
                              onClick={(e) => e.stopPropagation()}
                              title={`Open http://${s.ip_address} in a new tab`}
                              className="text-indigo-600 dark:text-indigo-400 hover:text-indigo-800 font-semibold hover:underline underline-offset-2"
                            >
                              {s.ip_address}
                            </a>
                          ) : (
                            <span className="text-slate-600 dark:text-slate-300">{s.ip_address || 'Dynamic'}</span>
                          )}
                        </div>
                        <div className="text-[11px] text-slate-400 dark:text-slate-500">
                          {s.mac_address || 'Active'}
                        </div>
                      </div>
                    </td>
                    {/* Which router the session came in on. Registered NAS
                        devices resolve to their friendly name with the IP
                        underneath; an unregistered gateway shows the bare IP. */}
                    <td className="text-xs">
                      {s.nas_ip ? (
                        <div className="flex items-center gap-1.5">
                          <Router size={13} className="text-emerald-500 shrink-0" />
                          <div className="leading-tight">
                            <div className="font-semibold text-slate-700">{s.nas_name || s.nas_ip}</div>
                            {s.nas_name && <div className="text-[10px] text-slate-400 font-mono">{s.nas_ip}</div>}
                          </div>
                        </div>
                      ) : (
                        <span className="text-slate-400">Unknown</span>
                      )}
                    </td>
                    <td>
                      <span className="pill info font-bold">{s.plan_name || 'Standard'}</span>
                    </td>
                    <td className="text-xs text-slate-600">
                      <div>{formatDuration(s.session_time)}</div>
                      <div className="text-[10px] text-slate-400">{s.start_time ? datet(s.start_time) : ''}</div>
                    </td>
                    <td
                      className="font-bold text-slate-800 text-xs cursor-pointer group"
                      onClick={(e) => { e.stopPropagation(); setSelectedForUsage(s) }}
                      title="Click to view live data usage graph"
                    >
                      <div className="group-hover:text-cyan-600 transition-colors flex items-center gap-1">
                        <span>{formatBytes(s.total_bytes || 0)}</span>
                        <Activity size={12} className="opacity-0 group-hover:opacity-100 text-cyan-500 transition-opacity" />
                      </div>
                      {(s.input_bytes || s.output_bytes) ? (
                        <div className="text-[10px] text-slate-400 font-normal flex items-center gap-1.5 mt-0.5">
                          <span title="Download (Rx)">↓ {formatBytes(s.output_bytes || 0)}</span>
                          <span>•</span>
                          <span title="Upload (Tx)">↑ {formatBytes(s.input_bytes || 0)}</span>
                        </div>
                      ) : null}
                    </td>
                    <td className="text-xs text-slate-500">
                      <div>{s.reseller_name || s.reseller_username || 'Admin Direct'}</div>
                      {s.seller_name && <div className="text-[10px] text-slate-400">{s.seller_name}</div>}
                      {s.ont_olt_name && (
                        <div
                          className="text-[11px] font-semibold leading-tight text-slate-600 dark:text-slate-300"
                          title={`Connected through ${s.ont_olt_name}`}
                        >
                          {s.ont_olt_name}
                        </div>
                      )}
                      {s.ont_name && (
                        <div className="text-[10px] font-mono text-slate-400" title="ONT name">{s.ont_name}</div>
                      )}
                    </td>
                    {!isSeller && (
                      <td onClick={(e) => e.stopPropagation()}>
                        {s.ont_olt_id && s.ont_inventory_id ? (
                          <button
                            type="button"
                            disabled={restartingId === s.ont_inventory_id}
                            onClick={() => setConfirmRestart({ open: true, oltId: s.ont_olt_id!, ontId: s.ont_inventory_id!, label: s.customer_username || s.username })}
                            className="inline-flex items-center gap-1 px-2.5 py-1 rounded-lg text-[11px] font-bold bg-indigo-50 border border-indigo-200 text-indigo-700 hover:bg-indigo-100 disabled:opacity-60 transition cursor-pointer"
                            title="Restart this customer's ONT/CPE through the OLT"
                          >
                            <RotateCcw size={12} className={restartingId === s.ont_inventory_id ? 'animate-spin' : ''} />
                            <span>{restartingId === s.ont_inventory_id ? 'Restarting…' : 'Restart CPE'}</span>
                          </button>
                        ) : (
                          <span className="text-slate-300">—</span>
                        )}
                      </td>
                    )}
                  </motion.tr>
                ))}
              </tbody>
            </table>
          )}
          {!loading && totalItems === 0 && (
            <EmptyState>
              {isSeller
                ? 'No active online voucher sessions connected at the moment.'
                : oltFilter !== 'all'
                ? `No online sessions connected via ${oltOptions.find((o) => o.value === oltFilter)?.label || oltFilter} right now.`
                : nasFilter !== 'all'
                ? `No online sessions connected via ${nasOptions.find((o) => o.value === nasFilter)?.label || nasFilter} right now.`
                : typeFilter === 'walled'
                ? 'No expired customers are connected to the walled garden right now.'
                : typeFilter === 'all'
                ? 'No active online customers connected at the moment.'
                : `No ${typeFilter === 'pppoe' ? 'PPPoE' : 'hotspot'} sessions are online right now.`}
            </EmptyState>
          )}
        </div>

        {totalItems > 0 && (
          <div className="px-4 pb-4 border-t border-slate-100 dark:border-slate-800">
            <Pagination meta={pageMeta} onPage={setPage} />
          </div>
        )}
      </GlassCard>

      <LiveUsageGraphModal
        open={!!selectedForUsage}
        onClose={() => setSelectedForUsage(null)}
        username={selectedForUsage?.voucher_code || selectedForUsage?.username || null}
        sessionMeta={{
          customer: selectedForUsage?.customer_username || selectedForUsage?.username,
          plan: selectedForUsage?.plan_name,
          ip_address: selectedForUsage?.ip_address,
          mac_address: selectedForUsage?.mac_address,
          start_time: selectedForUsage?.start_time,
          nas_name: selectedForUsage?.nas_name,
        }}
      />

      <ConfirmModal
        open={confirmDisconnect.open}
        onClose={() => setConfirmDisconnect({ open: false, username: null, label: null })}
        onConfirm={() => handleDisconnect(confirmDisconnect.username!)}
        title="Disconnect Session"
        message={`Are you sure you want to disconnect live session for '${confirmDisconnect.label}'?`}
        confirmText="Disconnect"
        tone="danger"
      />
      <ConfirmModal
        open={confirmRestart.open}
        onClose={() => setConfirmRestart({ open: false, oltId: null, ontId: null, label: null })}
        onConfirm={() => handleRestartCpe(confirmRestart.oltId!, confirmRestart.ontId!, confirmRestart.label || '')}
        title="Restart CPE"
        message={`Restart the ONT/CPE for '${confirmRestart.label}'? The customer's internet will drop for 1–2 minutes.`}
        confirmText="Restart"
      />

      <SubscriberDetailModal customerId={detailCustomerId} onClose={() => setDetailCustomerId(null)} />
    </div>
  )
}
