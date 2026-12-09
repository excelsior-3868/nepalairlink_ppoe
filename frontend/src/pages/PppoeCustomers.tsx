import { useState, useMemo, useRef, useEffect } from 'react'
import { createPortal } from 'react-dom'
import { motion } from 'framer-motion'
import {
  Users2, Plus, Zap, Pencil, Trash2, PauseCircle, PlayCircle, Unplug,
  Eye, Search, RotateCcw, Download, Router, Shield, Clock,
  AlertTriangle, CheckCircle, Activity, CheckCircle2, XCircle, Loader2,
  ArrowLeftRight, UserPlus, RefreshCw, ChevronDown, Lock
} from 'lucide-react'
import { api, apiError } from '../lib/api'
import { useQuery, invalidateCache } from '../lib/cache'
import { useAuth } from '../lib/auth'
import { rs, date, datet, bsDate, statusPill } from '../lib/format'
import {
  GlassCard, PageTitle, Modal, Pill, EmptyState, ConfirmModal, Toast,
  Spinner, CustomSelect, Combobox, Pagination, SelectOption, ToastState
} from '../components/ui'
import PppoeRechargeModal from '../components/PppoeRechargeModal'
import SubscriberDetailModal from '../components/SubscriberDetailModal'
import ChangePackageModal from '../components/ChangePackageModal'

const PER_PAGE = 15

const blankCustomer = {
  username: '',
  password: '',
  full_name: '',
  phone: '',
  address: '',
  plan_id: '',
  contract_price: '',
  periods: 1,
  activate_now: true,
  mac_bind: false,
  mac_address: '',
  nas_device_id: '',
  onu_serial_number: '',
  onu_id: '',
  simultaneous_use: 1,
  owner_id: '',
}

function CustomerActionsDropdown({
  customer,
  isOpen,
  onToggle,
  onClose,
  can,
  onEdit,
  onChangePackage,
  onRecharge,
  onSuspendResume,
  onDelete,
}: {
  customer: any
  isOpen: boolean
  onToggle: () => void
  onClose: () => void
  can: (perm: string) => boolean
  onEdit: () => void
  onChangePackage: () => void
  onRecharge: () => void
  onSuspendResume: () => void
  onDelete: () => void
}) {
  const btnRef = useRef<HTMLButtonElement>(null)
  const menuRef = useRef<HTMLDivElement>(null)
  const [coords, setCoords] = useState<{ top: number; left: number }>({ top: 0, left: 0 })

  const updatePosition = () => {
    if (!btnRef.current) return
    const rect = btnRef.current.getBoundingClientRect()
    const menuHeight = 210
    const spaceBelow = window.innerHeight - rect.bottom - 8
    const up = spaceBelow < menuHeight && rect.top > menuHeight
    const menuWidth = 195
    const left = Math.max(8, rect.right + window.scrollX - menuWidth)
    const top = up
      ? rect.top + window.scrollY - menuHeight - 4
      : rect.bottom + window.scrollY + 4

    setCoords({ top, left })
  }

  useEffect(() => {
    if (isOpen) {
      updatePosition()
      const handleScrollOrResize = () => updatePosition()
      window.addEventListener('resize', handleScrollOrResize)
      window.addEventListener('scroll', handleScrollOrResize, true)
      return () => {
        window.removeEventListener('resize', handleScrollOrResize)
        window.removeEventListener('scroll', handleScrollOrResize, true)
      }
    }
  }, [isOpen])

  useEffect(() => {
    if (!isOpen) return
    const handleClickOutside = (e: MouseEvent) => {
      if (
        btnRef.current &&
        !btnRef.current.contains(e.target as Node) &&
        menuRef.current &&
        !menuRef.current.contains(e.target as Node)
      ) {
        onClose()
      }
    }
    document.addEventListener('mousedown', handleClickOutside, true)
    return () => document.removeEventListener('mousedown', handleClickOutside, true)
  }, [isOpen, onClose])

  const isExpired = customer.status === 'expired' || (customer.expires_at && new Date(customer.expires_at) < new Date())

  return (
    <div className="relative inline-block text-left" onClick={(e) => e.stopPropagation()}>
      <button
        ref={btnRef}
        type="button"
        onClick={(e) => {
          e.stopPropagation()
          onToggle()
        }}
        className={`inline-flex items-center gap-1.5 px-3 py-1.5 rounded-xl border text-xs font-bold transition-all shadow-2xs cursor-pointer ${
          isOpen
            ? 'bg-indigo-50 border-indigo-300 text-indigo-700 dark:bg-indigo-950/60 dark:border-indigo-700 dark:text-indigo-300'
            : 'bg-white dark:bg-slate-800 border-slate-200 dark:border-slate-700 text-slate-700 dark:text-slate-200 hover:bg-slate-50 dark:hover:bg-slate-700/60'
        }`}
        title="Actions Menu"
      >
        <span>Actions</span>
        <ChevronDown size={14} className={`text-slate-400 transition-transform ${isOpen ? 'rotate-180 text-indigo-600' : ''}`} />
      </button>

      {isOpen &&
        createPortal(
          <div
            ref={menuRef}
            style={{
              position: 'absolute',
              top: coords.top,
              left: coords.left,
              width: 195,
              zIndex: 9999,
            }}
            onClick={(e) => e.stopPropagation()}
            className="rounded-2xl border border-slate-200/80 dark:border-slate-700 bg-white dark:bg-slate-900 shadow-xl p-1.5 text-xs text-slate-700 dark:text-slate-200 flex flex-col gap-0.5"
          >
            {/* Edit */}
            {can('create_pppoe_customer') && (
              <button
                type="button"
                onClick={() => {
                  onClose()
                  onEdit()
                }}
                className="w-full flex items-center gap-2.5 px-3 py-2 rounded-xl text-left font-semibold hover:bg-slate-100 dark:hover:bg-slate-800 transition-colors cursor-pointer"
              >
                <Pencil size={15} className="text-slate-400 shrink-0" />
                <span>Edit Profile</span>
              </button>
            )}

            {/* Change Package */}
            {can('create_pppoe_customer') && (
              <button
                type="button"
                onClick={() => {
                  onClose()
                  onChangePackage()
                }}
                className="w-full flex items-center gap-2.5 px-3 py-2 rounded-xl text-left font-semibold hover:bg-amber-50 dark:hover:bg-amber-950/40 text-amber-700 dark:text-amber-400 transition-colors cursor-pointer"
              >
                <ArrowLeftRight size={15} className="text-amber-500 shrink-0" />
                <span>Change Package</span>
              </button>
            )}

            {/* Recharge (if expired) */}
            {can('recharge_pppoe_customer') && isExpired && (
              <button
                type="button"
                onClick={() => {
                  onClose()
                  onRecharge()
                }}
                className="w-full flex items-center gap-2.5 px-3 py-2 rounded-xl text-left font-semibold hover:bg-indigo-50 dark:hover:bg-indigo-950/40 text-indigo-600 dark:text-indigo-400 transition-colors cursor-pointer"
              >
                <Zap size={15} className="text-indigo-500 shrink-0" />
                <span>Recharge Subscription</span>
              </button>
            )}

            <div className="h-px bg-slate-100 dark:bg-slate-800 my-1" />

            {/* Suspend / Resume */}
            {can('suspend_pppoe_customer') &&
              (customer.status === 'suspended' ? (
                <button
                  type="button"
                  onClick={() => {
                    onClose()
                    onSuspendResume()
                  }}
                  className="w-full flex items-center gap-2.5 px-3 py-2 rounded-xl text-left font-semibold hover:bg-emerald-50 dark:hover:bg-emerald-950/40 text-emerald-600 dark:text-emerald-400 transition-colors cursor-pointer"
                >
                  <PlayCircle size={15} className="text-emerald-500 shrink-0" />
                  <span>Resume Subscription</span>
                </button>
              ) : (
                <button
                  type="button"
                  onClick={() => {
                    onClose()
                    onSuspendResume()
                  }}
                  className="w-full flex items-center gap-2.5 px-3 py-2 rounded-xl text-left font-semibold hover:bg-amber-50 dark:hover:bg-amber-950/40 text-amber-600 dark:text-amber-400 transition-colors cursor-pointer"
                >
                  <PauseCircle size={15} className="text-amber-500 shrink-0" />
                  <span>Suspend Subscription</span>
                </button>
              ))}

            {/* Delete */}
            {can('delete_pppoe_customer') && (
              <>
                <div className="h-px bg-slate-100 dark:bg-slate-800 my-1" />
                <button
                  type="button"
                  onClick={() => {
                    onClose()
                    onDelete()
                  }}
                  className="w-full flex items-center gap-2.5 px-3 py-2 rounded-xl text-left font-semibold hover:bg-rose-50 dark:hover:bg-rose-950/40 text-rose-600 dark:text-rose-400 transition-colors cursor-pointer"
                >
                  <Trash2 size={15} className="text-rose-500 shrink-0" />
                  <span>Delete Subscriber</span>
                </button>
              </>
            )}
          </div>,
          document.body
        )}
    </div>
  )
}

export default function PppoeCustomers() {
  const { user, can } = useAuth()
  const isAdmin = user?.role === 'admin'
  const isReseller = user?.role === 'reseller'

  // Subscriptions Table State
  const [search, setSearch] = useState('')
  const [statusFilter, setStatusFilter] = useState('all')
  const [planFilter, setPlanFilter] = useState('all')
  const [resellerFilter, setResellerFilter] = useState('all')
  // Which stat tile is selected. Mirrors the server's `view` param 1:1.
  // Dashboard tiles deep-link here with ?view=, so seed from the URL.
  const [view, setView] = useState<'all' | 'active' | 'expiring_7d' | 'expired_suspended' | 'online' | 'new_today' | 'renewed_today'>(() => {
    const v = new URLSearchParams(window.location.search).get('view')
    return v && ['active', 'expiring_7d', 'expired_suspended', 'online', 'new_today', 'renewed_today'].includes(v) ? (v as any) : 'all'
  })
  const [page, setPage] = useState(1)

  // Modals state
  const [openActionId, setOpenActionId] = useState<number | null>(null)
  const [createModalOpen, setCreateModalOpen] = useState(false)
  const [editModalOpen, setEditModalOpen] = useState(false)
  const [modalTab, setModalTab] = useState<'identity' | 'subscription' | 'network'>('identity')
  const [form, setForm] = useState<any>(blankCustomer)
  const [editCustomer, setEditCustomer] = useState<any>(null)

  const [rechargeModalOpen, setRechargeModalOpen] = useState(false)
  const [selectedForRecharge, setSelectedForRecharge] = useState<any>(null)
  const [changePackageModalOpen, setChangePackageModalOpen] = useState(false)
  const [selectedForPackageChange, setSelectedForPackageChange] = useState<any>(null)

  // Real-time Username Duplication Check State
  const [usernameChecking, setUsernameChecking] = useState(false)
  const [usernameStatus, setUsernameStatus] = useState<{ available: boolean; message: string } | null>(null)

  const [detailCustomerId, setDetailCustomerId] = useState<number | null>(null)

  const [confirmModal, setConfirmModal] = useState<{
    open: boolean
    type: 'suspend' | 'resume' | 'disconnect' | 'delete'
    customer: any
  }>({ open: false, type: 'suspend', customer: null })

  const [err, setErr] = useState('')
  const [busy, setBusy] = useState(false)

  const [toast, setToast] = useState<ToastState | null>(null)
  useEffect(() => {
    if (!toast) return
    const t = setTimeout(() => setToast(null), 4000)
    return () => clearTimeout(t)
  }, [toast])

  // Real-time username duplication check with debounce
  useEffect(() => {
    if (!createModalOpen && !editModalOpen) {
      setUsernameStatus(null)
      setUsernameChecking(false)
      return
    }

    const uname = (form.username || '').trim()
    if (!uname || uname.length < 3) {
      setUsernameStatus(null)
      setUsernameChecking(false)
      return
    }

    // If editing and username matches current subscriber's username, it's valid
    if (editModalOpen && editCustomer && uname === editCustomer.username) {
      setUsernameStatus({ available: true, message: 'Current subscriber username.' })
      setUsernameChecking(false)
      return
    }

    const timer = setTimeout(async () => {
      setUsernameChecking(true)
      try {
        const params: any = { username: uname }
        if (editModalOpen && editCustomer) {
          params.ignore_id = editCustomer.id
        }
        const res = await api.get('/pppoe/customers/check-username', { params })
        if (res.data?.data) {
          setUsernameStatus(res.data.data)
        }
      } catch {
        // Silently ignore transient network errors
      } finally {
        setUsernameChecking(false)
      }
    }, 350)

    return () => clearTimeout(timer)
  }, [form.username, createModalOpen, editModalOpen, editCustomer])

  // Data fetching. /pppoe/customers is server-paginated AND server-filtered, so
  // the filters travel with the request rather than being applied to one page's
  // worth of rows — filtering client-side would only ever search the visible 15.
  const custFilters = () => {
    const p: Record<string, string> = {}
    if (search.trim()) p.q = search.trim()
    if (statusFilter !== 'all') p.status = statusFilter
    if (planFilter !== 'all') p.plan_id = planFilter
    if (isAdmin && resellerFilter !== 'all') p.owner_id = resellerFilter
    if (view !== 'all') p.view = view
    return p
  }
  const custKey = new URLSearchParams(custFilters()).toString()
  const isFiltered = custKey !== ''

  // Selecting a tile and picking a status are two ways to say the same thing,
  // so they clear each other rather than combining into a contradiction like
  // "Active subscribers that are expired".
  const selectView = (v: typeof view) => {
    setView((prev) => (prev === v ? 'all' : v))
    setStatusFilter('all')
    setPage(1)
  }

  // Reset to page 1 at render time (not in an effect) when the filters change,
  // or the first request after a filter change fires against a stale page.
  const lastCustKey = useRef(custKey)
  if (lastCustKey.current !== custKey) {
    lastCustKey.current = custKey
    if (page !== 1) setPage(1)
  }

  const { data: custPage, loading, refetch: refetchCustomers } = useQuery<any>(
    `pppoe/customers?page=${page}&${custKey}`,
    () => api.get('/pppoe/customers', { params: { page, per_page: PER_PAGE, ...custFilters() } }).then((r) => r.data.data)
  )
  const customers: any[] = Array.isArray(custPage?.data) ? custPage.data : []

  const { data: summary = null, refetch: refetchSummary } = useQuery<any>(
    // Deliberately unfiltered: the tiles are whole-estate totals, so they stay
    // put while you click between them instead of collapsing to the selection.
    'pppoe/customers/summary',
    () => api.get('/pppoe/customers/summary').then((r) => r.data.data)
  )

  const { data: plans = [] } = useQuery<any[]>('plans?type=pppoe&active_only=1', () =>
    api.get('/plans?type=pppoe&active_only=1').then((r) => r.data.data)
  )

  const { data: allNas = [] } = useQuery<any[]>('nas', () =>
    api.get('/nas').then((r) => r.data.data)
  )

  const { data: resellersRes } = useQuery<any>('users?role=reseller&per_page=200', () =>
    isAdmin ? api.get('/users?role=reseller&per_page=200').then((r) => r.data.data.data) : Promise.resolve([])
  )
  const allResellers = useMemo(() => resellersRes || [], [resellersRes])

  const loadAll = () => {
    refetchCustomers()
    refetchSummary()
    invalidateCache('pppoe')
  }

  // Filter options
  const planOptions = useMemo(() => {
    return plans.map((p) => ({
      value: String(p.id),
      label: `${p.name} (${p.bandwidth || 'Unlimited'}) - ${rs(p.selling_price)} / ${p.validity_days} Days`,
      badge: <span className="text-[10px] bg-indigo-50 text-indigo-600 font-bold px-2 py-0.5 rounded-full border border-indigo-100/50">{p.validity_days} Days</span>
    }))
  }, [plans])

  const filterPlanOptions = useMemo(() => {
    const opts: SelectOption[] = [{ value: 'all', label: 'All Internet Plans' }]
    plans.forEach((p) => opts.push({ value: String(p.id), label: p.name }))
    return opts
  }, [plans])

  const statusOptions: SelectOption[] = [
    { value: 'all', label: 'All Statuses' },
    { value: 'active', label: 'Active Subscribers' },
    { value: 'pending', label: 'Pending (Not Activated)' },
    { value: 'expired', label: 'Expired Subscription' },
    { value: 'suspended', label: 'Suspended' },
    { value: 'terminated', label: 'Terminated' },
  ]

  const nasOptions = useMemo(() => {
    // Keyed by device id: the API takes nas_device_id and denormalises nasname
    // into pppoe_customers.nas_ip itself.
    const opts: SelectOption[] = [{ value: '', label: '— No Restriction (Any Router) —' }]
    allNas.forEach((n: any) => opts.push({ value: String(n.id), label: `${n.name} (${n.nasname})` }))
    return opts
  }, [allNas])

  const resellerOptions = useMemo(() => {
    // Resellers only: the empty value stays unlisted and simply means the admin
    // is creating the subscriber for themselves (no delegation).
    const opts: SelectOption[] = []
    allResellers.forEach((r: any) => opts.push({ value: String(r.id), label: r.name }))
    return opts
  }, [allResellers])

  const filterResellerOptions = useMemo(() => {
    const opts: SelectOption[] = [{ value: 'all', label: 'All Resellers / Owners' }]
    opts.push({ value: 'admin', label: 'System Admin Direct' })
    allResellers.forEach((r: any) => opts.push({ value: String(r.id), label: `Reseller: ${r.name}` }))
    return opts
  }, [allResellers])

  // Open Create
  const openCreate = () => {
    setForm({
      ...blankCustomer,
      plan_id: plans[0]?.id ? String(plans[0].id) : '',
      owner_id: isReseller ? String(user?.id) : '',
    })
    setModalTab('identity')
    setErr('')
    setUsernameStatus(null)
    setUsernameChecking(false)
    setCreateModalOpen(true)
  }

  // Open Edit
  const openEdit = (c: any) => {
    setEditCustomer(c)
    setForm({
      username: c.username || '',
      password: c.password || '',
      full_name: c.full_name || '',
      phone: c.phone || '',
      address: c.address || '',
      plan_id: c.plan_id ? String(c.plan_id) : '',
      contract_price: c.contract_price !== null && c.contract_price !== undefined ? String(c.contract_price) : '',
      mac_bind: Boolean(c.mac_bind),
      mac_address: c.mac_address || '',
      nas_device_id: c.nas_device_id ? String(c.nas_device_id) : '',
      onu_serial_number: c.onu_serial_number || '',
      onu_id: c.onu_id || '',
      simultaneous_use: c.simultaneous_use || 1,
      owner_id: c.owner_id ? String(c.owner_id) : '',
    })
    setUsernameStatus({ available: true, message: 'Current subscriber username.' })
    setUsernameChecking(false)
    setModalTab('identity')
    setErr('')
    setEditModalOpen(true)
  }

  // Handle Save Create
  const handleSaveCreate = async () => {
    setErr('')
    const currentUsername = form.username.trim()
    const currentPassword = form.password.trim()
    const currentPhone = form.phone.trim()

    if (!currentUsername) {
      setErr('Username / Login ID is required.')
      return
    }

    if (currentUsername.length < 3) {
      setErr('Username must be at least 3 characters.')
      return
    }

    if (!/^[A-Za-z0-9._@-]{3,64}$/.test(currentUsername)) {
      setErr('Username can only contain letters, numbers, and . _ @ -')
      return
    }

    if (usernameStatus && !usernameStatus.available) {
      setErr(usernameStatus.message || 'This username is already taken.')
      return
    }

    if (!currentPassword) {
      setErr('PPPoE Password is required.')
      return
    }

    if (!currentPhone) {
      setErr('Mobile Number is required.')
      return
    }

    const cleanPhone = currentPhone.replace(/[\s-]/g, '')
    const nepaliMobileRegex = /^(?:\+?977[- ]?)?9[6-8]\d{8}$/
    if (!nepaliMobileRegex.test(cleanPhone)) {
      setErr('Please enter a valid 10-digit Mobile Number (e.g. 98XXXXXXXX, 97XXXXXXXX).')
      return
    }

    if (!form.plan_id) {
      setErr('Internet Plan is required.')
      return
    }

    setBusy(true)
    try {
      const payload: any = {
        username: currentUsername || undefined,
        password: currentPassword || undefined,
        full_name: form.full_name.trim() || null,
        phone: form.phone.trim() || null,
        address: form.address.trim() || null,
        plan_id: Number(form.plan_id),
        contract_price: form.contract_price !== '' ? Number(form.contract_price) : null,
        periods: Number(form.periods || 1),
        activate_now: Boolean(form.activate_now),
        mac_bind: Boolean(form.mac_bind),
        mac_address: form.mac_address.trim() || null,
        nas_device_id: form.nas_device_id ? Number(form.nas_device_id) : null,
        onu_serial_number: form.onu_serial_number.trim() || null,
        onu_id: form.onu_id.trim() || null,
        simultaneous_use: Number(form.simultaneous_use || 1),
      }
      // Delegation is expressed as owner_id; the service derives reseller_id
      // from the owner's role.
      if (isAdmin && form.owner_id) {
        payload.owner_id = Number(form.owner_id)
      }

      await api.post('/pppoe/customers', payload)
      setCreateModalOpen(false)
      loadAll()
    } catch (e) {
      setErr(apiError(e))
    } finally {
      setBusy(false)
    }
  }

  // Handle Save Edit
  const handleSaveEdit = async () => {
    if (!editCustomer) return
    setErr('')

    const currentUsername = form.username.trim()
    if (!currentUsername) {
      setErr('Username / Login ID is required.')
      return
    }

    if (currentUsername.length < 3) {
      setErr('Username must be at least 3 characters.')
      return
    }

    if (!/^[A-Za-z0-9._@-]{3,64}$/.test(currentUsername)) {
      setErr('Username can only contain letters, numbers, and . _ @ -')
      return
    }

    if (usernameStatus && !usernameStatus.available) {
      setErr(usernameStatus.message || 'This username is already taken.')
      return
    }

    if (!form.password.trim()) {
      setErr('PPPoE Password cannot be empty.')
      return
    }

    if (!form.phone.trim()) {
      setErr('Mobile Number is required.')
      return
    }

    const cleanPhone = form.phone.trim().replace(/[\s-]/g, '')
    const nepaliMobileRegex = /^(?:\+?977[- ]?)?9[6-8]\d{8}$/
    if (!nepaliMobileRegex.test(cleanPhone)) {
      setErr('Please enter a valid 10-digit Mobile Number (e.g. 98XXXXXXXX, 97XXXXXXXX).')
      return
    }

    setBusy(true)
    try {
      const payload: any = {
        username: currentUsername,
        password: form.password.trim(),
        full_name: form.full_name.trim() || null,
        phone: form.phone.trim() || null,
        address: form.address.trim() || null,
        contract_price: form.contract_price !== '' ? Number(form.contract_price) : null,
        mac_bind: Boolean(form.mac_bind),
        mac_address: form.mac_address.trim() || null,
        nas_device_id: form.nas_device_id ? Number(form.nas_device_id) : null,
        onu_serial_number: form.onu_serial_number.trim() || null,
        onu_id: form.onu_id.trim() || null,
        simultaneous_use: Number(form.simultaneous_use || 1),
      }

      await api.put(`/pppoe/customers/${editCustomer.id}`, payload)
      setEditModalOpen(false)
      loadAll()
    } catch (e) {
      setErr(apiError(e))
    } finally {
      setBusy(false)
    }
  }

  // Open Detail
  const openDetail = (c: any) => setDetailCustomerId(c.id)

  // Handle Actions (Suspend / Resume / Disconnect / Delete)
  const handleConfirmAction = async () => {
    const { type, customer } = confirmModal
    if (!customer) return
    setBusy(true)
    try {
      if (type === 'suspend') {
        await api.patch(`/pppoe/customers/${customer.id}/suspend`)
      } else if (type === 'resume') {
        await api.patch(`/pppoe/customers/${customer.id}/resume`)
      } else if (type === 'disconnect') {
        const res = await api.post(`/pppoe/customers/${customer.id}/disconnect`)
        const results = Array.isArray(res.data?.data) ? res.data.data : []
        const disconnected = results.filter((r: any) => r?.status === 'disconnected').length
        // Backend returns 200 even when every session was skipped/failed (no
        // active session, unresolvable NAS, unreachable router) — the message
        // carries the real outcome, so surface it either way instead of a
        // silent no-op on success or a blocking native alert on failure.
        setToast({
          ok: disconnected > 0,
          text: res.data?.message || (disconnected > 0 ? 'Session disconnected.' : 'Disconnect did not complete.'),
        })
      } else if (type === 'delete') {
        await api.delete(`/pppoe/customers/${customer.id}`)
      }
      setConfirmModal({ open: false, type: 'suspend', customer: null })
      loadAll()
    } catch (e) {
      setToast({ ok: false, text: apiError(e) })
    } finally {
      setBusy(false)
    }
  }

  // Export CSV
  const handleExportCsv = () => {
    window.open('/api/pppoe/customers/export', '_blank')
  }

  // Filtering and paging are both done by the server (see custFilters above),
  // so the rows for this page are exactly what came back.
  const paginatedCustomers = customers
  const totalPages = custPage?.last_page ?? 1

  return (
    <div className="space-y-6">
      <PageTitle
        title="Customer List"
        subtitle="Manage broadband internet subscribers, subscriptions, live sessions, and recharge billing"
        icon={<Router size={22} className="text-indigo-500" />}
        action={
          <div className="flex items-center gap-2">
            <button
              type="button"
              onClick={handleExportCsv}
              className="px-3 py-2 text-xs font-semibold bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 text-slate-700 dark:text-slate-200 hover:bg-slate-50 dark:hover:bg-slate-700 rounded-xl transition flex items-center gap-1.5 shadow-sm"
              title="Export Subscribers CSV"
            >
              <Download size={15} />
              <span>Export CSV</span>
            </button>
            {can('create_pppoe_customer') && (
              <motion.button
                whileTap={{ scale: 0.95 }}
                className="btn-primary flex items-center gap-2"
                onClick={openCreate}
              >
                <Plus size={16} /> New Customer
              </motion.button>
            )}
          </div>
        }
      />

      <div className="space-y-6">
          {/* Stat Cards — each one is a filter for the list below. */}
          <div className="grid grid-cols-2 sm:grid-cols-3 lg:grid-cols-4 2xl:grid-cols-7 gap-3.5">
            {([
              { key: 'all',               label: 'Total Subscribers',   value: summary?.total ?? customers.length, icon: <Users2 size={18} />,        tone: 'indigo',  valueClass: 'text-slate-900 dark:text-white' },
              { key: 'active',            label: 'Active',              value: summary?.active ?? 0,               icon: <CheckCircle size={18} />,   tone: 'emerald', valueClass: 'text-emerald-600 dark:text-emerald-400' },
              { key: 'expiring_7d',       label: 'Expiring Soon',       value: summary?.expiring_7d ?? 0,          icon: <Clock size={18} />,         tone: 'amber',   valueClass: 'text-amber-600 dark:text-amber-400' },
              { key: 'expired_suspended', label: 'Expired / Suspended', value: summary?.expired_suspended ?? 0,    icon: <AlertTriangle size={18} />, tone: 'rose',    valueClass: 'text-rose-600 dark:text-rose-400' },
              { key: 'online',            label: 'Online Live',         value: summary?.online ?? 0,               icon: <Activity size={18} />,      tone: 'sky',     valueClass: 'text-sky-600 dark:text-sky-400' },
              { key: 'new_today',         label: 'New Today',           value: summary?.new_today ?? 0,            icon: <UserPlus size={18} />,      tone: 'purple',  valueClass: 'text-purple-600 dark:text-purple-400' },
              { key: 'renewed_today',     label: 'Recharged Today',     value: summary?.renewed_today ?? 0,        icon: <RefreshCw size={18} />,     tone: 'blue',    valueClass: 'text-blue-600 dark:text-blue-400' },
            ] as const).map((c, i) => {
              const selected = view === c.key
              const iconTone: Record<string, string> = {
                indigo: 'bg-indigo-50 dark:bg-indigo-950/50 text-indigo-600 dark:text-indigo-400',
                emerald: 'bg-emerald-50 dark:bg-emerald-950/50 text-emerald-600 dark:text-emerald-400',
                amber: 'bg-amber-50 dark:bg-amber-950/50 text-amber-600 dark:text-amber-400',
                rose: 'bg-rose-50 dark:bg-rose-950/50 text-rose-600 dark:text-rose-400',
                sky: 'bg-sky-50 dark:bg-sky-950/50 text-sky-600 dark:text-sky-400',
                purple: 'bg-purple-50 dark:bg-purple-950/50 text-purple-600 dark:text-purple-400',
                blue: 'bg-blue-50 dark:bg-blue-950/50 text-blue-600 dark:text-blue-400',
              }
              const activeBorder: Record<string, string> = {
                indigo: '!border-indigo-500 !border-2 shadow-indigo-500/20 shadow-md',
                emerald: '!border-emerald-500 !border-2 shadow-emerald-500/20 shadow-md',
                amber: '!border-amber-500 !border-2 shadow-amber-500/20 shadow-md',
                rose: '!border-rose-500 !border-2 shadow-rose-500/20 shadow-md',
                sky: '!border-sky-500 !border-2 shadow-sky-500/20 shadow-md',
                purple: '!border-purple-500 !border-2 shadow-purple-500/20 shadow-md',
                blue: '!border-blue-500 !border-2 shadow-blue-500/20 shadow-md',
              }
              return (
                <button
                  key={c.key}
                  type="button"
                  onClick={() => selectView(c.key)}
                  aria-pressed={selected}
                  title={selected ? 'Clear this filter' : `Show only ${c.label}`}
                  className={`text-left rounded-[28px] transition focus:outline-none focus-visible:ring-2 focus-visible:ring-indigo-500 hover:-translate-y-0.5 ${
                    i === 6 ? 'col-span-2 sm:col-span-1' : ''
                  }`}
                >
                  <GlassCard className={`p-3.5 flex items-center gap-3 h-full transition-all ${
                    selected ? activeBorder[c.tone] : ''
                  }`}>
                    <div className={`w-10 h-10 rounded-xl flex items-center justify-center shrink-0 ${iconTone[c.tone]}`}>
                      {c.icon}
                    </div>
                    <div className="min-w-0">
                      <div className="text-[11px] text-slate-500 font-medium leading-tight">{c.label}</div>
                      <div className={`text-lg font-bold mt-0.5 ${c.valueClass}`}>{c.value}</div>
                    </div>
                  </GlassCard>
                </button>
              )
            })}
          </div>

          {/* Filter Bar */}
          <GlassCard className="p-4 space-y-3">
            <div className="flex flex-col md:flex-row gap-3 items-center justify-between">
              <div className="relative w-full md:w-80">
                <Search size={16} className="absolute left-3.5 top-1/2 -translate-y-1/2 text-slate-400" />
                <input
                  type="text"
                  placeholder="Search username, name, phone, IP, MAC, CPE Serial..."
                  value={search}
                  onChange={(e) => { setSearch(e.target.value); setPage(1) }}
                  className="w-full pl-9 pr-3.5 py-2 text-xs bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 rounded-xl focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500 outline-none"
                />
              </div>

              <div className="flex flex-col sm:flex-row sm:flex-wrap sm:items-center gap-3 w-full md:w-auto">
                {/* Each select gets its own track and a floor width, so the three
                    read as separate controls instead of one run-on strip. */}
                <div className="w-full sm:w-48 shrink-0">
                  <CustomSelect
                    value={statusFilter}
                    onChange={(v) => { setStatusFilter(v); setView('all'); setPage(1) }}
                    options={statusOptions}
                  />
                </div>

                <div className="w-full sm:w-52 shrink-0">
                  <CustomSelect
                    value={planFilter}
                    onChange={(v) => { setPlanFilter(v); setPage(1) }}
                    options={filterPlanOptions}
                  />
                </div>

                {isAdmin && (
                  <div className="w-full sm:w-56 shrink-0">
                    <CustomSelect
                      value={resellerFilter}
                      onChange={(v) => { setResellerFilter(v); setPage(1) }}
                      options={filterResellerOptions}
                    />
                  </div>
                )}

                {(search || statusFilter !== 'all' || planFilter !== 'all' || resellerFilter !== 'all' || view !== 'all') && (
                  <button
                    type="button"
                    onClick={() => {
                      setSearch('')
                      setStatusFilter('all')
                      setPlanFilter('all')
                      setResellerFilter('all')
                      setView('all')
                      setPage(1)
                    }}
                    className="p-2 text-slate-500 hover:text-slate-800 dark:hover:text-slate-200 hover:bg-slate-100 dark:hover:bg-slate-800 rounded-xl transition"
                    title="Reset Filters"
                  >
                    <RotateCcw size={16} />
                  </button>
                )}
              </div>
            </div>
          </GlassCard>

          {/* Subscribers Table */}
          <GlassCard className="overflow-hidden">
            {!loading && totalPages > 1 && (
              <div className="p-4 border-b border-slate-100 dark:border-slate-800 [&>div]:mt-0">
                <Pagination meta={custPage} onPage={setPage} />
              </div>
            )}
            {loading ? (
              <Spinner />
            ) : paginatedCustomers.length === 0 ? (
              <EmptyState
                title={isFiltered ? 'No Matching Customers' : 'No Customers Yet'}
                subtitle={isFiltered
                  ? 'No customers match your search or filter criteria. Try clearing the filters.'
                  : 'Click New Customer to onboard your first one.'}
              >
                {!isFiltered && can('create_pppoe_customer') && (
                  <div className="pt-4">
                    <button onClick={openCreate} className="btn-primary inline-flex items-center gap-2">
                      <Plus size={16} /> New Customer
                    </button>
                  </div>
                )}
              </EmptyState>
            ) : (
              <div className="overflow-x-auto">
                <table className="w-full text-left text-xs border-collapse">
                  <thead>
                    <tr className="border-b border-slate-200/80 dark:border-slate-800/80 bg-slate-50/50 dark:bg-slate-800/50 text-slate-500 dark:text-slate-400 font-semibold">
                      <th className="py-3 px-4">Username</th>
                      <th className="py-3 px-4">Subscriber Name</th>
                      <th className="py-3 px-4">Reseller</th>
                      <th className="py-3 px-4">Internet Plan</th>
                      <th className="py-3 px-4">Subscription Expiry</th>
                      <th className="py-3 px-4">Online Status</th>
                      <th className="py-3 px-4">Status</th>
                      <th className="py-3 px-4 text-right">Actions</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-slate-100 dark:divide-slate-800">
                    {paginatedCustomers.map((c) => {
                      const isExpired = c.expires_at && new Date(c.expires_at) < new Date()
                      return (
                        <tr key={c.id} onClick={() => openDetail(c)} title="Click to view subscriber details" className="hover:bg-slate-50/80 dark:hover:bg-slate-800/40 transition cursor-pointer">
                          {/* Username & Phone */}
                          <td className="py-3 px-4">
                            <div className="font-semibold text-slate-900 dark:text-slate-100 font-mono">
                              {c.username}
                            </div>
                            {c.phone && (
                              <div className="text-[10px] text-slate-400 font-mono mt-0.5">{c.phone}</div>
                            )}
                          </td>

                          {/* Subscriber Name */}
                          <td className="py-3 px-4">
                            <div className="font-medium text-slate-800 dark:text-slate-200">
                              {c.full_name || <span className="text-slate-400 italic font-normal">No Name Provided</span>}
                            </div>
                          </td>

                          {/* Reseller */}
                          <td className="py-3 px-4">
                            {c.reseller ? (
                              <span className="inline-flex items-center text-xs font-bold text-purple-700 dark:text-purple-300 bg-purple-50 dark:bg-purple-950/60 border border-purple-200/80 dark:border-purple-800/80 px-2.5 py-0.5 rounded-full">
                                {c.reseller.name}
                              </span>
                            ) : (
                              <span className="text-slate-400 text-xs">—</span>
                            )}
                          </td>

                          {/* Internet Plan */}
                          <td className="py-3 px-4">
                            <div className="font-medium text-slate-800 dark:text-slate-200">{c.plan?.name || '—'}</div>
                            <div className="text-[11px] text-slate-400">{c.plan?.bandwidth || 'Unlimited Speed'}</div>
                          </td>

                          {/* Subscription Expiry */}
                          <td className="py-3 px-4">
                            {c.expires_at ? (
                              <div>
                                <div className={`font-semibold ${isExpired ? 'text-rose-600 dark:text-rose-400' : 'text-slate-800 dark:text-slate-200'}`}>
                                  {date(c.expires_at)}
                                </div>
                                <div className="text-[11px] text-slate-400">{bsDate(c.expires_at)}</div>
                              </div>
                            ) : (
                              <span className="text-slate-400 italic">Not Activated</span>
                            )}
                          </td>

                          {/* Online Status */}
                          <td className="py-3 px-4">
                            <div className="flex flex-col items-start gap-1">
                              {c.is_online ? (
                                <span className="inline-flex items-center gap-1.5 px-2.5 py-0.5 rounded-full text-[10px] font-bold bg-emerald-50 dark:bg-emerald-950/60 text-emerald-700 dark:text-emerald-300 border border-emerald-200/80 dark:border-emerald-800/80">
                                  <span className="relative flex h-2 w-2">
                                    <span className="animate-ping absolute inline-flex h-full w-full rounded-full bg-emerald-400 opacity-75"></span>
                                    <span className="relative inline-flex rounded-full h-2 w-2 bg-emerald-500"></span>
                                  </span>
                                  Online
                                </span>
                              ) : c.is_walled_garden ? (
                                <span
                                  className="inline-flex items-center gap-1.5 px-2.5 py-0.5 rounded-full text-[10px] font-bold bg-sky-50 dark:bg-sky-950/60 text-sky-700 dark:text-sky-300 border border-sky-200/80 dark:border-sky-800/80"
                                  title="Expired account connected to the walled garden: it can reach only the payment page until renewed."
                                >
                                  <Lock size={10} className="shrink-0" />
                                  Walled garden
                                </span>
                              ) : (
                                <span className="inline-flex items-center gap-1.5 px-2.5 py-0.5 rounded-full text-[10px] font-semibold bg-slate-100 dark:bg-slate-800/80 text-slate-500 dark:text-slate-400 border border-slate-200/70 dark:border-slate-700/70">
                                  <span className="h-1.5 w-1.5 rounded-full bg-slate-400 dark:bg-slate-500" />
                                  Offline
                                </span>
                              )}

                              {c.onu_serial_number ? (
                                <div className="font-mono text-[11px] font-bold text-slate-800 dark:text-slate-200 tracking-tight" title={`CPE Serial: ${c.onu_serial_number}`}>
                                  {c.onu_serial_number}
                                </div>
                              ) : (
                                <div className="text-[10px] text-slate-400 font-mono">—</div>
                              )}

                              {c.is_online || c.is_walled_garden ? (
                                c.session_start && (
                                  <span className="text-[10px] text-slate-400 font-mono">
                                    Since {date(c.session_start)}
                                  </span>
                                )
                              ) : (
                                c.last_session_at ? (
                                  <span className="text-[10px] text-slate-400 font-mono" title={`Last active: ${datet(c.last_session_at)}`}>
                                    Seen {date(c.last_session_at)}
                                  </span>
                                ) : (
                                  <span className="text-[10px] text-slate-400 font-mono">
                                    Never Connected
                                  </span>
                                )
                              )}
                            </div>
                          </td>

                          {/* Status */}
                          <td className="py-3 px-4">
                            <Pill tone={(statusPill[c.status] as any) || 'info'} className="capitalize">
                              {c.status}
                            </Pill>
                          </td>
                          <td className="py-3 px-4 text-right" onClick={(e) => e.stopPropagation()}>
                            <CustomerActionsDropdown
                              customer={c}
                              isOpen={openActionId === c.id}
                              onToggle={() => setOpenActionId((prev) => (prev === c.id ? null : c.id))}
                              onClose={() => setOpenActionId(null)}
                              can={can}
                              onEdit={() => openEdit(c)}
                              onChangePackage={() => { setSelectedForPackageChange(c); setChangePackageModalOpen(true) }}
                              onRecharge={() => { setSelectedForRecharge(c); setRechargeModalOpen(true) }}
                              onSuspendResume={() => setConfirmModal({ open: true, type: c.status === 'suspended' ? 'resume' : 'suspend', customer: c })}
                              onDelete={() => setConfirmModal({ open: true, type: 'delete', customer: c })}
                            />
                          </td>
                        </tr>
                      )
                    })}
                  </tbody>
                </table>
              </div>
            )}

            {totalPages > 1 && (
              <div className="p-4 border-t border-slate-100 dark:border-slate-800 flex justify-end">
                <Pagination meta={custPage} onPage={setPage} />
              </div>
            )}
          </GlassCard>
      </div>

      {/* Create Subscriber Modal (3 Tabs) */}
      <Modal
        open={createModalOpen}
        onClose={() => setCreateModalOpen(false)}
        title="Create PPPoE Subscriber"
        widthClassName="max-w-xl"
      >
        <div className="space-y-4">
          <div className="flex items-center border-b border-slate-200 dark:border-slate-800">
            <button
              type="button"
              onClick={() => setModalTab('identity')}
              className={`px-4 py-2 text-xs font-semibold border-b-2 transition ${modalTab === 'identity' ? 'border-indigo-600 text-indigo-600 dark:text-indigo-400' : 'border-transparent text-slate-500 hover:text-slate-700'}`}
            >
              Account Credentials
            </button>
            <button
              type="button"
              onClick={() => setModalTab('subscription')}
              className={`px-4 py-2 text-xs font-semibold border-b-2 transition ${modalTab === 'subscription' ? 'border-indigo-600 text-indigo-600 dark:text-indigo-400' : 'border-transparent text-slate-500 hover:text-slate-700'}`}
            >
              Subscription Plan
            </button>
            <button
              type="button"
              onClick={() => setModalTab('network')}
              className={`px-4 py-2 text-xs font-semibold border-b-2 transition ${modalTab === 'network' ? 'border-indigo-600 text-indigo-600 dark:text-indigo-400' : 'border-transparent text-slate-500 hover:text-slate-700'}`}
            >
              Network & MAC
            </button>
          </div>

          {/* Identity Tab */}
          {modalTab === 'identity' && (
            <div className="space-y-3.5 pt-1">
              <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    Username / Login ID <span className="text-rose-500">*</span>
                  </label>
                  <div className="relative">
                    <input
                      type="text"
                      placeholder="e.g. user_pokhara_01"
                      value={form.username}
                      onChange={(e) => setForm({ ...form, username: e.target.value })}
                      className={`w-full pl-3 pr-9 py-2 text-sm bg-white dark:bg-slate-800 border rounded-xl outline-none font-mono transition ${
                        usernameStatus
                          ? usernameStatus.available
                            ? 'border-emerald-500/80 focus:ring-2 focus:ring-emerald-500/20'
                            : 'border-rose-500/80 focus:ring-2 focus:ring-rose-500/20'
                          : 'border-slate-200 dark:border-slate-700 focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500'
                      }`}
                    />
                    <div className="absolute right-2.5 top-1/2 -translate-y-1/2 flex items-center pointer-events-none">
                      {usernameChecking && <Loader2 className="w-4 h-4 text-indigo-500 animate-spin" />}
                      {!usernameChecking && usernameStatus && usernameStatus.available && (
                        <CheckCircle2 className="w-4 h-4 text-emerald-500" />
                      )}
                      {!usernameChecking && usernameStatus && !usernameStatus.available && (
                        <XCircle className="w-4 h-4 text-rose-500" />
                      )}
                    </div>
                  </div>
                  {usernameChecking && (
                    <p className="text-[11px] text-indigo-500 mt-1 flex items-center gap-1">
                      Checking availability...
                    </p>
                  )}
                  {!usernameChecking && usernameStatus && (
                    <p
                      className={`text-[11px] mt-1 flex items-center gap-1 font-medium ${
                        usernameStatus.available ? 'text-emerald-600 dark:text-emerald-400' : 'text-rose-500'
                      }`}
                    >
                      {usernameStatus.message}
                    </p>
                  )}
                  {!usernameChecking && !usernameStatus && (
                    <p className="text-[11px] text-slate-400 mt-1">
                      Letters, numbers, and . _ @ - (at least 3 characters)
                    </p>
                  )}
                </div>

                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    PPPoE Password <span className="text-rose-500">*</span>
                  </label>
                  <input
                    type="text"
                    placeholder="Enter PPPoE password"
                    value={form.password}
                    onChange={(e) => setForm({ ...form, password: e.target.value })}
                    className="w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 rounded-xl focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500 outline-none font-mono"
                  />
                </div>
              </div>

              <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    Full Name
                  </label>
                  <input
                    type="text"
                    placeholder="e.g. John Doe"
                    value={form.full_name}
                    onChange={(e) => setForm({ ...form, full_name: e.target.value })}
                    className="w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 rounded-xl focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500 outline-none"
                  />
                </div>

                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    Mobile Number <span className="text-rose-500">*</span>
                  </label>
                  <input
                    type="tel"
                    placeholder="e.g. 98XXXXXXXX"
                    value={form.phone}
                    onChange={(e) => setForm({ ...form, phone: e.target.value.replace(/\D/g, '').slice(0, 13) })}
                    inputMode="numeric"
                    maxLength={13}
                    className={`w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border rounded-xl outline-none transition ${
                      form.phone && !/^(?:\+?977[- ]?)?9[6-8]\d{8}$/.test(form.phone.trim().replace(/[\s-]/g, ''))
                        ? 'border-amber-400 focus:ring-2 focus:ring-amber-400/20'
                        : 'border-slate-200 dark:border-slate-700 focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500'
                    }`}
                  />
                  {form.phone && !/^(?:\+?977[- ]?)?9[6-8]\d{8}$/.test(form.phone.trim().replace(/[\s-]/g, '')) ? (
                    <p className="text-[11px] text-amber-600 dark:text-amber-400 mt-1">
                      Please enter a valid 10-digit mobile number (e.g. 98XXXXXXXX, 97XXXXXXXX).
                    </p>
                  ) : (
                    <p className="text-[11px] text-slate-400 mt-1">
                      Valid 10-digit mobile number starting with 98, 97, or 96
                    </p>
                  )}
                </div>
              </div>

              <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    Physical Address / Location
                  </label>
                  <input
                    type="text"
                    placeholder="e.g. Ward 4, Pokhara"
                    value={form.address}
                    onChange={(e) => setForm({ ...form, address: e.target.value })}
                    className="w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 rounded-xl focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500 outline-none"
                  />
                </div>
              </div>

              {isAdmin && (
                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    On the Behalf of
                  </label>
                  <CustomSelect
                    value={form.owner_id}
                    onChange={(v) => setForm({ ...form, owner_id: v })}
                    options={resellerOptions}
                    placeholder="Select a reseller (optional)"
                    searchable
                  />
                </div>
              )}
            </div>
          )}

          {/* Subscription Tab */}
          {modalTab === 'subscription' && (
            <div className="space-y-3.5 pt-1">
              <div>
                <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                  Internet Plan <span className="text-rose-500">*</span>
                </label>
                <Combobox
                  value={form.plan_id}
                  onChange={(v) => setForm({ ...form, plan_id: v })}
                  options={planOptions}
                  placeholder="Select subscription plan..."
                />
              </div>

              <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    Contract Price Override (NPR)
                  </label>
                  <input
                    type="number"
                    min={0}
                    step="any"
                    placeholder="Optional (Default: Plan Price)"
                    value={form.contract_price}
                    onChange={(e) => setForm({ ...form, contract_price: e.target.value })}
                    className="w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 rounded-xl focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500 outline-none"
                  />
                </div>

                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    Initial Validity Multiplier
                  </label>
                  <input
                    type="number"
                    min={1}
                    max={24}
                    value={form.periods}
                    onChange={(e) => setForm({ ...form, periods: parseInt(e.target.value) || 1 })}
                    className="w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 rounded-xl focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500 outline-none"
                  />
                </div>
              </div>

              <div className="pt-2 border-t border-slate-100 dark:border-slate-800">
                <label className="flex items-center gap-2.5 cursor-pointer">
                  <input
                    type="checkbox"
                    checked={form.activate_now}
                    onChange={(e) => setForm({ ...form, activate_now: e.target.checked })}
                    className="w-4 h-4 rounded text-indigo-600 focus:ring-indigo-500 border-slate-300 dark:border-slate-700"
                  />
                  <span className="text-xs font-medium text-slate-700 dark:text-slate-300">
                    Activate Immediately & Create First Recharge Record
                  </span>
                </label>
                <p className="text-[11px] text-slate-400 mt-1 ml-6.5">
                  If unchecked, subscriber will be saved in Pending status without wallet deduction.
                </p>
              </div>
            </div>
          )}

          {/* Network Tab */}
          {modalTab === 'network' && (
            <div className="space-y-3.5 pt-1">
              <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    Router / NAS Restriction
                  </label>
                  <CustomSelect
                    value={form.nas_device_id}
                    onChange={(v) => setForm({ ...form, nas_device_id: v })}
                    options={nasOptions}
                  />
                </div>
              </div>

              <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    ONU Serial Number (Optional)
                  </label>
                  <input
                    type="text"
                    placeholder="e.g. HWTC12345678"
                    value={form.onu_serial_number}
                    onChange={(e) => setForm({ ...form, onu_serial_number: e.target.value })}
                    maxLength={64}
                    className="w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 rounded-xl focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500 outline-none font-mono"
                  />
                </div>

                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    ONU ID (Optional)
                  </label>
                  <input
                    type="text"
                    placeholder="e.g. 1/1/3:12"
                    value={form.onu_id}
                    onChange={(e) => setForm({ ...form, onu_id: e.target.value })}
                    maxLength={32}
                    className="w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 rounded-xl focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500 outline-none font-mono"
                  />
                </div>
              </div>

              <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    Manual MAC Address (Optional)
                  </label>
                  <input
                    type="text"
                    placeholder="e.g. AA:BB:CC:DD:EE:FF"
                    value={form.mac_address}
                    onChange={(e) => setForm({ ...form, mac_address: e.target.value })}
                    className="w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 rounded-xl focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500 outline-none font-mono"
                  />
                </div>

                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    Simultaneous Connections
                  </label>
                  <input
                    type="number"
                    min={1}
                    max={10}
                    value={form.simultaneous_use}
                    onChange={(e) => setForm({ ...form, simultaneous_use: parseInt(e.target.value) || 1 })}
                    className="w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 rounded-xl focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500 outline-none"
                  />
                </div>
              </div>

              <div className="pt-2 border-t border-slate-100 dark:border-slate-800">
                <label className="flex items-center gap-2.5 cursor-pointer">
                  <input
                    type="checkbox"
                    checked={form.mac_bind}
                    onChange={(e) => setForm({ ...form, mac_bind: e.target.checked })}
                    className="w-4 h-4 rounded text-indigo-600 focus:ring-indigo-500 border-slate-300 dark:border-slate-700"
                  />
                  <span className="text-xs font-medium text-slate-700 dark:text-slate-300">
                    Enable Automatic MAC Binding
                  </span>
                </label>
                <p className="text-[11px] text-slate-400 mt-1 ml-6.5">
                  When enabled, FreeRADIUS binds the subscriber's MAC address on first login.
                </p>
              </div>
            </div>
          )}

          {err && (
            <div className="pill danger w-full justify-center py-2 text-xs font-medium">
              {err}
            </div>
          )}

          <div className="flex items-center justify-between pt-3 border-t border-slate-100 dark:border-slate-800">
            <div className="flex items-center gap-1.5 text-xs text-slate-400">
              <Shield size={13} />
              <span>FreeRADIUS Sync Enabled</span>
            </div>
            <div className="flex items-center gap-2">
              <button
                type="button"
                onClick={() => setCreateModalOpen(false)}
                disabled={busy}
                className="px-4 py-2 text-xs font-semibold text-slate-600 dark:text-slate-300 hover:bg-slate-100 dark:hover:bg-slate-800 rounded-xl transition"
              >
                Cancel
              </button>
              <button
                type="button"
                onClick={handleSaveCreate}
                disabled={busy}
                className="px-5 py-2 text-xs font-semibold bg-indigo-600 hover:bg-indigo-700 text-white rounded-xl shadow-sm hover:shadow transition disabled:opacity-50 flex items-center gap-2"
              >
                {busy && <div className="w-3.5 h-3.5 rounded-full border-2 border-white/20 border-t-white animate-spin" />}
                <span>Create Subscriber</span>
              </button>
            </div>
          </div>
        </div>
      </Modal>

      {/* Edit Subscriber Modal */}
      <Modal
        open={editModalOpen}
        onClose={() => setEditModalOpen(false)}
        title={`Edit Subscriber: ${form.username.trim() || editCustomer?.username}`}
        widthClassName="max-w-xl"
      >
        <div className="space-y-4">
          <div className="flex items-center border-b border-slate-200 dark:border-slate-800">
            <button
              type="button"
              onClick={() => setModalTab('identity')}
              className={`px-4 py-2 text-xs font-semibold border-b-2 transition ${modalTab === 'identity' ? 'border-indigo-600 text-indigo-600 dark:text-indigo-400' : 'border-transparent text-slate-500 hover:text-slate-700'}`}
            >
              Account Credentials
            </button>
            <button
              type="button"
              onClick={() => setModalTab('subscription')}
              className={`px-4 py-2 text-xs font-semibold border-b-2 transition ${modalTab === 'subscription' ? 'border-indigo-600 text-indigo-600 dark:text-indigo-400' : 'border-transparent text-slate-500 hover:text-slate-700'}`}
            >
              Contract Pricing
            </button>
            <button
              type="button"
              onClick={() => setModalTab('network')}
              className={`px-4 py-2 text-xs font-semibold border-b-2 transition ${modalTab === 'network' ? 'border-indigo-600 text-indigo-600 dark:text-indigo-400' : 'border-transparent text-slate-500 hover:text-slate-700'}`}
            >
              Network & MAC
            </button>
          </div>

          {modalTab === 'identity' && (
            <div className="space-y-3.5 pt-1">
              <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    Username / Login ID <span className="text-rose-500">*</span>
                  </label>
                  <div className="relative">
                    <input
                      type="text"
                      placeholder="e.g. user_pokhara_01"
                      value={form.username}
                      onChange={(e) => setForm({ ...form, username: e.target.value })}
                      className={`w-full pl-3 pr-9 py-2 text-sm bg-white dark:bg-slate-800 border rounded-xl outline-none font-mono transition ${
                        usernameStatus
                          ? usernameStatus.available
                            ? 'border-emerald-500/80 focus:ring-2 focus:ring-emerald-500/20'
                            : 'border-rose-500/80 focus:ring-2 focus:ring-rose-500/20'
                          : 'border-slate-200 dark:border-slate-700 focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500'
                      }`}
                    />
                    <div className="absolute right-2.5 top-1/2 -translate-y-1/2 flex items-center pointer-events-none">
                      {usernameChecking && <Loader2 className="w-4 h-4 text-indigo-500 animate-spin" />}
                      {!usernameChecking && usernameStatus && usernameStatus.available && (
                        <CheckCircle2 className="w-4 h-4 text-emerald-500" />
                      )}
                      {!usernameChecking && usernameStatus && !usernameStatus.available && (
                        <XCircle className="w-4 h-4 text-rose-500" />
                      )}
                    </div>
                  </div>
                  {usernameChecking && (
                    <p className="text-[11px] text-indigo-500 mt-1 flex items-center gap-1">
                      Checking availability...
                    </p>
                  )}
                  {!usernameChecking && usernameStatus && (
                    <p
                      className={`text-[11px] mt-1 flex items-center gap-1 font-medium ${
                        usernameStatus.available ? 'text-emerald-600 dark:text-emerald-400' : 'text-rose-500'
                      }`}
                    >
                      {usernameStatus.message}
                    </p>
                  )}
                  {!usernameChecking && !usernameStatus && (
                    <p className="text-[11px] text-slate-400 mt-1">
                      Letters, numbers, and . _ @ - (at least 3 characters)
                    </p>
                  )}
                </div>

                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    PPPoE Password <span className="text-rose-500">*</span>
                  </label>
                  <input
                    type="text"
                    value={form.password}
                    onChange={(e) => setForm({ ...form, password: e.target.value })}
                    className="w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 rounded-xl focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500 outline-none font-mono"
                  />
                </div>
              </div>

              {editCustomer && form.username.trim() && form.username.trim() !== editCustomer.username && (
                <div className="p-2.5 bg-amber-50 dark:bg-amber-950/30 border border-amber-200 dark:border-amber-900/50 rounded-xl">
                  <p className="text-[11px] text-amber-700 dark:text-amber-300 flex items-center gap-1.5">
                    <AlertTriangle size={13} className="shrink-0 text-amber-500" />
                    <span>
                      Changing the username will update FreeRADIUS credentials and disconnect any active session. The subscriber must reconnect using the new username.
                    </span>
                  </p>
                </div>
              )}

              <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    Full Name
                  </label>
                  <input
                    type="text"
                    value={form.full_name}
                    onChange={(e) => setForm({ ...form, full_name: e.target.value })}
                    className="w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 rounded-xl focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500 outline-none"
                  />
                </div>

                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    Mobile Number <span className="text-rose-500">*</span>
                  </label>
                  <input
                    type="tel"
                    placeholder="e.g. 98XXXXXXXX"
                    value={form.phone}
                    onChange={(e) => setForm({ ...form, phone: e.target.value.replace(/\D/g, '').slice(0, 13) })}
                    inputMode="numeric"
                    maxLength={13}
                    className={`w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border rounded-xl outline-none transition ${
                      form.phone && !/^(?:\+?977[- ]?)?9[6-8]\d{8}$/.test(form.phone.trim().replace(/[\s-]/g, ''))
                        ? 'border-amber-400 focus:ring-2 focus:ring-amber-400/20'
                        : 'border-slate-200 dark:border-slate-700 focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500'
                    }`}
                  />
                  {form.phone && !/^(?:\+?977[- ]?)?9[6-8]\d{8}$/.test(form.phone.trim().replace(/[\s-]/g, '')) ? (
                    <p className="text-[11px] text-amber-600 dark:text-amber-400 mt-1">
                      Please enter a valid 10-digit mobile number (e.g. 98XXXXXXXX, 97XXXXXXXX).
                    </p>
                  ) : (
                    <p className="text-[11px] text-slate-400 mt-1">
                      Valid 10-digit mobile number starting with 98, 97, or 96
                    </p>
                  )}
                </div>
              </div>

              <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    Physical Address
                  </label>
                  <input
                    type="text"
                    value={form.address}
                    onChange={(e) => setForm({ ...form, address: e.target.value })}
                    className="w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 rounded-xl focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500 outline-none"
                  />
                </div>
              </div>
            </div>
          )}

          {modalTab === 'subscription' && (
            <div className="space-y-3.5 pt-1">
              <div>
                <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                  Contract Price Override (NPR)
                </label>
                <input
                  type="number"
                  min={0}
                  step="any"
                  placeholder="Leave blank to charge plan selling price"
                  value={form.contract_price}
                  onChange={(e) => setForm({ ...form, contract_price: e.target.value })}
                  className="w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 rounded-xl focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500 outline-none"
                />
              </div>

              <div className="p-3 bg-slate-50 dark:bg-slate-800/40 rounded-xl border border-slate-200/60 dark:border-slate-700/60 text-xs space-y-1">
                <div className="font-semibold text-slate-700 dark:text-slate-300">To switch the subscriber's base plan:</div>
                <div className="text-slate-500">
                  Perform a recharge and select the new plan. The next billing cycle will automatically adopt the new speed limit.
                </div>
              </div>
            </div>
          )}

          {modalTab === 'network' && (
            <div className="space-y-3.5 pt-1">
              <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    Router / NAS Restriction
                  </label>
                  <CustomSelect
                    value={form.nas_device_id}
                    onChange={(v) => setForm({ ...form, nas_device_id: v })}
                    options={nasOptions}
                  />
                </div>
              </div>

              <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    ONU Serial Number (Optional)
                  </label>
                  <input
                    type="text"
                    placeholder="e.g. HWTC12345678"
                    value={form.onu_serial_number}
                    onChange={(e) => setForm({ ...form, onu_serial_number: e.target.value })}
                    maxLength={64}
                    className="w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 rounded-xl focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500 outline-none font-mono"
                  />
                </div>

                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    ONU ID (Optional)
                  </label>
                  <input
                    type="text"
                    placeholder="e.g. 1/1/3:12"
                    value={form.onu_id}
                    onChange={(e) => setForm({ ...form, onu_id: e.target.value })}
                    maxLength={32}
                    className="w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 rounded-xl focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500 outline-none font-mono"
                  />
                </div>
              </div>

              <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    Bound MAC Address
                  </label>
                  <input
                    type="text"
                    placeholder="Clear to reset MAC lock"
                    value={form.mac_address}
                    onChange={(e) => setForm({ ...form, mac_address: e.target.value })}
                    className="w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 rounded-xl focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500 outline-none font-mono"
                  />
                </div>

                <div>
                  <label className="block text-xs font-semibold text-slate-600 dark:text-slate-300 mb-1.5">
                    Simultaneous Connections
                  </label>
                  <input
                    type="number"
                    min={1}
                    max={10}
                    value={form.simultaneous_use}
                    onChange={(e) => setForm({ ...form, simultaneous_use: parseInt(e.target.value) || 1 })}
                    className="w-full px-3 py-2 text-sm bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-700 rounded-xl focus:ring-2 focus:ring-indigo-500/20 focus:border-indigo-500 outline-none"
                  />
                </div>
              </div>

              <div className="pt-2 border-t border-slate-100 dark:border-slate-800">
                <label className="flex items-center gap-2.5 cursor-pointer">
                  <input
                    type="checkbox"
                    checked={form.mac_bind}
                    onChange={(e) => setForm({ ...form, mac_bind: e.target.checked })}
                    className="w-4 h-4 rounded text-indigo-600 focus:ring-indigo-500 border-slate-300 dark:border-slate-700"
                  />
                  <span className="text-xs font-medium text-slate-700 dark:text-slate-300">
                    Enable Automatic MAC Binding
                  </span>
                </label>
              </div>
            </div>
          )}

          {err && (
            <div className="pill danger w-full justify-center py-2 text-xs font-medium">
              {err}
            </div>
          )}

          <div className="flex items-center justify-end gap-2 pt-3 border-t border-slate-100 dark:border-slate-800">
            <button
              type="button"
              onClick={() => setEditModalOpen(false)}
              disabled={busy}
              className="px-4 py-2 text-xs font-semibold text-slate-600 dark:text-slate-300 hover:bg-slate-100 dark:hover:bg-slate-800 rounded-xl transition"
            >
              Cancel
            </button>
            <button
              type="button"
              onClick={handleSaveEdit}
              disabled={busy}
              className="px-5 py-2 text-xs font-semibold bg-indigo-600 hover:bg-indigo-700 text-white rounded-xl shadow-sm hover:shadow transition disabled:opacity-50 flex items-center gap-2"
            >
              {busy && <div className="w-3.5 h-3.5 rounded-full border-2 border-white/20 border-t-white animate-spin" />}
              <span>Save Changes</span>
            </button>
          </div>
        </div>
      </Modal>

      {/* Recharge Modal Component */}
      <PppoeRechargeModal
        open={rechargeModalOpen}
        onClose={() => setRechargeModalOpen(false)}
        customer={selectedForRecharge}
        onSuccess={loadAll}
      />

      {/* Change Package Modal Component */}
      <ChangePackageModal
        open={changePackageModalOpen}
        onClose={() => setChangePackageModalOpen(false)}
        customer={selectedForPackageChange}
        onSuccess={loadAll}
      />

      {/* Subscriber details (profile, sessions, recharges) */}
      <SubscriberDetailModal customerId={detailCustomerId} onClose={() => setDetailCustomerId(null)} />

      {/* Confirmation Modals for Actions */}
      <ConfirmModal
        open={confirmModal.open}
        onClose={() => setConfirmModal({ open: false, type: 'suspend', customer: null })}
        onConfirm={handleConfirmAction}
        title={
          confirmModal.type === 'suspend'
            ? 'Suspend PPPoE Subscriber'
            : confirmModal.type === 'resume'
            ? 'Resume PPPoE Subscriber'
            : confirmModal.type === 'disconnect'
            ? 'Disconnect Active Session'
            : 'Delete PPPoE Subscriber'
        }
        message={
          confirmModal.type === 'suspend'
            ? `Are you sure you want to suspend subscriber "${confirmModal.customer?.username}"? Their active session will be disconnected and further logins blocked.`
            : confirmModal.type === 'resume'
            ? `Are you sure you want to resume subscriber "${confirmModal.customer?.username}"? FreeRADIUS access will be restored immediately.`
            : confirmModal.type === 'disconnect'
            ? `Send a CoA disconnect request for subscriber "${confirmModal.customer?.username}"? Their active session will terminate immediately.`
            : `Are you sure you want to permanently delete subscriber "${confirmModal.customer?.username}"? Their credentials will be erased from FreeRADIUS.`
        }
        confirmText={
          confirmModal.type === 'suspend'
            ? 'Suspend Subscriber'
            : confirmModal.type === 'resume'
            ? 'Resume Subscriber'
            : confirmModal.type === 'disconnect'
            ? 'Disconnect Session'
            : 'Delete Subscriber'
        }
      />

      <Toast toast={toast} onDismiss={() => setToast(null)} />
    </div>
  )
}
