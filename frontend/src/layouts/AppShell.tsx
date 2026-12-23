import { useState, useEffect, useRef } from 'react'
import { NavLink, Outlet, useNavigate, useLocation } from 'react-router-dom'
import { AnimatePresence, motion } from 'framer-motion'
import {
  LayoutDashboard, Package, Users2, Store, Wallet as WalletIcon,
  Database, Ticket, LogOut, Wifi, Router, ShieldCheck, Shield,
  ChevronDown, ChevronRight, ChevronsLeft, Key, Gauge, ArrowLeftRight, Menu, X, Terminal, Calendar,
  BookOpen, Receipt, Scale, CreditCard, UsersRound, Palette, TrendingUp, Activity, Percent,
  Network, Server, Radio, AlertTriangle, UserCog, Rocket
} from 'lucide-react'

import { Role, roleAllowed, useAuth } from '../lib/auth'
import { useBranding } from '../lib/branding'
import { rs, gb } from '../lib/format'
import ImpersonateModal from '../components/ImpersonateModal'
import ChangePasswordModal from '../components/ChangePasswordModal'
import InstallAppButton from '../components/InstallAppButton'
import { ThemeToggle } from '../lib/theme'

// The panel's two widths, and the page offsets that track them. The rail is
// sized so a 44px logo tile and a 40px avatar both land centered while the nav
// icons keep the same x they have when open — the edge travels, the icons don't.
const SIDEBAR_FULL = 256
const SIDEBAR_RAIL = 68
const CONTENT_OFFSET_FULL = '17rem'      // 16px gutter + 256px panel
const CONTENT_OFFSET_RAIL = '5.25rem'    // 16px gutter + 68px panel

interface NavItem {
  to?: string;
  label: string;
  icon: any;
  roles: Role[];
  color: string;
  perm?: string | string[];
  /** Hotspot/voucher-only entry — hidden when the system is PPPoE only. */
  hotspot?: boolean;
  children?: { to: string; label: string; roles: Role[]; icon: any; color: string; perm?: string | string[]; hotspot?: boolean }[];
}

const NAV: NavItem[] = [
  { to: '/', label: 'Dashboard', icon: LayoutDashboard, roles: ['admin', 'reseller', 'seller'], color: 'text-blue-500', perm: 'dashboard' },
  { to: '/financial-dashboard', label: 'Financial Dashboard', icon: Scale, roles: ['admin', 'reseller', 'seller'], color: 'text-blue-600' },
  { to: '/online-users', label: 'Online Customers', icon: UsersRound, roles: ['admin', 'reseller', 'seller'], color: 'text-cyan-500' },
  { to: '/plans/hotspot', label: 'Hotspot Plans', icon: Wifi, roles: ['admin'], color: 'text-sky-500', perm: 'view_plans', hotspot: true },
  { to: '/plans/bandwidth', label: 'Bandwidth Plans', icon: Package, roles: ['admin'], color: 'text-indigo-500', perm: 'view_plans' },
  { to: '/plans/hotspot', label: 'Hotspot Plans', icon: Wifi, roles: ['reseller', 'seller'], color: 'text-sky-500', perm: 'view_plans', hotspot: true },
  {
    label: 'Customer',
    icon: Router,
    roles: ['admin', 'reseller'],
    color: 'text-indigo-500',
    perm: ['view_pppoe', 'view_plans'],
    children: [
      { to: '/pppoe/customers', label: 'Customer List', roles: ['admin', 'reseller'], icon: Users2, color: 'text-indigo-500', perm: 'view_pppoe' },
      { to: '/pppoe/sales-summary', label: 'Sales Summary', roles: ['admin', 'reseller'], icon: TrendingUp, color: 'text-emerald-500', perm: 'view_pppoe' },
      { to: '/pppoe/commission-summary', label: 'Sales Commission', roles: ['admin', 'reseller'], icon: Percent, color: 'text-amber-500', perm: 'view_pppoe' },
      { to: '/plans/pppoe', label: 'Package Plan', roles: ['admin', 'reseller'], icon: Package, color: 'text-violet-500', perm: 'view_plans' },
    ]
  },
  { to: '/package-approvals', label: 'Package Approvals', icon: Package, roles: ['super_admin'], color: 'text-violet-500' },
  { to: '/admins', label: 'Admin Accounts', icon: Users2, roles: ['super_admin'], color: 'text-indigo-500' },
  { to: '/resellers', label: 'Add/View Resellers', icon: Users2, roles: ['admin'], color: 'text-purple-500', perm: 'view_resellers' },
  { to: '/sellers', label: 'Add/View Sellers', icon: Store, roles: ['admin', 'reseller'], color: 'text-amber-500', perm: 'view_sellers', hotspot: true },
  { to: '/funds', label: 'Wallet / GB Allocation', icon: WalletIcon, roles: ['admin', 'reseller', 'seller'], color: 'text-emerald-500' },
  {
    label: 'OLTs',
    icon: Network,
    roles: ['admin', 'reseller'],
    color: 'text-cyan-500',
    perm: ['view_olts', 'view_registered_onts', 'olt_provisioning', 'view_olt_audit_log'],
    children: [
      { to: '/nms/devices', label: 'OLT List', roles: ['admin', 'reseller'], icon: Server, color: 'text-indigo-500', perm: 'view_olts' },
      { to: '/nms/registered-onts', label: 'Registered ONTs', roles: ['admin', 'reseller'], icon: Radio, color: 'text-emerald-500', perm: 'view_registered_onts' },
      { to: '/nms/provisioning', label: 'OLT Provisioning', roles: ['admin', 'reseller'], icon: Terminal, color: 'text-violet-500', perm: 'olt_provisioning' },
      { to: '/nms/audit', label: 'Audit Log', roles: ['admin', 'reseller'], icon: BookOpen, color: 'text-slate-500', perm: 'view_olt_audit_log' },
    ]
  },
  { to: '/vouchers', label: 'Voucher Sales', icon: Ticket, roles: ['admin', 'reseller', 'seller'], color: 'text-rose-500', perm: ['generate_voucher', 'reports'], hotspot: true },
  { to: '/diagnostics', label: 'Customer Diagnostic', icon: Terminal, roles: ['admin', 'reseller', 'seller'], color: 'text-slate-600' },
  { to: '/monitoring', label: 'System Monitor', icon: Activity, roles: ['super_admin'], color: 'text-emerald-500' },
  { to: '/ledger', label: 'Accounting & Ledger', icon: BookOpen, roles: ['admin', 'reseller', 'seller'], color: 'text-emerald-500' },
  {
    label: 'Settings',

    icon: Shield,
    roles: ['super_admin'],
    color: 'text-slate-500',
    children: [
      { to: '/settings/branding', label: 'Branding', roles: ['super_admin'], icon: Palette, color: 'text-indigo-500' },
      { to: '/settings/security', label: 'Security (2FA)', roles: ['super_admin'], icon: Shield, color: 'text-emerald-500' },
      { to: '/settings/payment-methods', label: 'Payment Methods', roles: ['super_admin'], icon: CreditCard, color: 'text-sky-500' },
      { to: '/settings/chart-of-accounts', label: 'Chart of Accounts', roles: ['super_admin'], icon: BookOpen, color: 'text-emerald-600' },
      { to: '/settings/system-load', label: 'System Load', roles: ['super_admin'], icon: WalletIcon, color: 'text-emerald-500' },
      { to: '/settings/voucher-card', label: 'Voucher Card', roles: ['super_admin'], icon: Ticket, color: 'text-rose-500', hotspot: true },
      { to: '/settings/api-tokens', label: 'API Tokens', roles: ['super_admin'], icon: Key, color: 'text-indigo-500', perm: 'manage_api_tokens' },
      { to: '/settings/seasons', label: 'Season Duration', roles: ['super_admin'], icon: Calendar, color: 'text-amber-500' },
      { to: '/nas', label: 'NAS / Routers', roles: ['super_admin'], icon: Router, color: 'text-violet-500' },
      { to: '/permissions', label: 'Permissions', roles: ['super_admin'], icon: ShieldCheck, color: 'text-rose-600' },
      { to: '/logs', label: 'Login Logs', roles: ['super_admin'], icon: ShieldCheck, color: 'text-pink-500' },
      { to: '/settings/deployment', label: 'Deployment Guide', roles: ['super_admin'], icon: Rocket, color: 'text-sky-500' },
      { to: '/settings/high-availability', label: 'High Availability', roles: ['super_admin'], icon: ShieldCheck, color: 'text-teal-500' },
    ]
  }
]


interface NavListProps {
  items: NavItem[];
  location: any;
  expanded: Record<string, boolean>;
  toggleExpanded: (label: string) => void;
  user: { role: Role; name: string; super_admin?: boolean };
  can: (perm?: string | string[]) => boolean;
  onNavigate?: () => void;
  /** Icon rail: the panel clips its own labels, so nothing here changes shape. */
  collapsed?: boolean;
  /** Reopens the panel when a collapsed parent item is clicked. */
  onExpandSidebar?: () => void;
}

// One markup path serves both states. Icons are `shrink-0` and labels are
// `flex-1 min-w-0`, so the panel's own width animation squeezes every label out
// on the same curve — no per-item layout animation, and no element swap that
// could pop mid-transition.
const NavList = ({ items, location, expanded, toggleExpanded, user, can, onNavigate, collapsed = false, onExpandSidebar }: NavListProps) => (
  <nav className="flex flex-col gap-1 flex-1 overflow-y-auto overflow-x-hidden">
    {items.map((it) => {
      const label = it.to === '/funds' && user.role !== 'admin' ? 'GB Allocation' : it.label
      const fade = collapsed ? 'app-sidebar-label-out' : 'app-sidebar-label-in'
      const labelClass = `app-sidebar-label ${fade} min-w-0 flex-1 overflow-hidden whitespace-nowrap text-left`

      if (it.children) {
        const hasActiveChild = it.children.some((c) => location.pathname === c.to)
        const open = !!expanded[it.label] && !collapsed

        return (
          <div key={it.label} className="flex flex-col">
            <button
              onClick={() => {
                // The rail has no room for a nested list: reopen the panel and
                // let the group unfold inside it.
                if (collapsed) {
                  onExpandSidebar?.()
                  if (!expanded[it.label]) toggleExpanded(it.label)
                  return
                }
                toggleExpanded(it.label)
              }}
              title={collapsed ? label : undefined}
              aria-label={collapsed ? label : undefined}
              aria-expanded={open}
              className={`app-sidebar-nav-item app-sidebar-nav-item-header w-full group ${
                hasActiveChild ? 'app-sidebar-nav-item-active' : 'app-sidebar-nav-item-idle'
              }`}
            >
              <it.icon size={18} className={`shrink-0 transition-transform group-hover:scale-110 ${it.color}`} />
              <span className={labelClass}>{label}</span>
              {/* No `transition-transform` here — the utility layer would beat
                  .app-sidebar-label and the fade would pop. That class already
                  transitions transform and opacity together. */}
              <ChevronRight size={14} className={`app-sidebar-label ${fade} shrink-0 ${open ? 'rotate-90' : ''}`} />
            </button>

            <AnimatePresence initial={false}>
              {open && (
                <motion.div
                  key="submenu"
                  initial={{ height: 0, opacity: 0 }}
                  animate={{ height: 'auto', opacity: 1 }}
                  exit={{ height: 0, opacity: 0 }}
                  transition={{ duration: 0.24, ease: [0.16, 1, 0.3, 1] }}
                  className="overflow-hidden"
                >
                  <div className="pl-4 flex flex-col gap-1 mt-1 border-l border-slate-100 dark:border-slate-800 ml-4">
                    {it.children
                      .filter((c) => roleAllowed(user, c.roles) && can(c.perm))
                      .map((c) => (
                        <NavLink
                          key={c.to}
                          to={c.to}
                          onClick={onNavigate}
                          className={({ isActive }) =>
                            `app-sidebar-nav-item text-sm group ${
                              isActive ? 'app-sidebar-nav-item-active' : 'app-sidebar-nav-item-idle'
                            }`
                          }
                        >
                          <c.icon size={16} className={`shrink-0 transition-transform group-hover:scale-110 ${c.color}`} />
                          <span className="min-w-0 flex-1 overflow-hidden whitespace-nowrap">{c.label}</span>
                        </NavLink>
                      ))}
                  </div>
                </motion.div>
              )}
            </AnimatePresence>
          </div>
        )
      }
      return (
        <NavLink
          key={it.to}
          to={it.to!}
          end={it.to === '/'}
          onClick={onNavigate}
          title={collapsed ? label : undefined}
          aria-label={collapsed ? label : undefined}
          className={({ isActive }) =>
            `app-sidebar-nav-item w-full group ${
              isActive ? 'app-sidebar-nav-item-active' : 'app-sidebar-nav-item-idle'
            }`
          }
        >
          <it.icon size={18} className={`shrink-0 transition-transform group-hover:scale-110 ${it.color}`} />
          <span className={labelClass}>{label}</span>
        </NavLink>
      )
    })}
  </nav>
)

export default function AppShell() {
  const { user, logout, can, impersonating, stopImpersonating } = useAuth()
  const [impersonateOpen, setImpersonateOpen] = useState(false)
  const { branding } = useBranding()
  const nav = useNavigate()
  const location = useLocation()
  const [expanded, setExpanded] = useState<Record<string, boolean>>({
    Plan: location.pathname.startsWith('/plans') && location.pathname !== '/plans/pppoe',
    Customer: location.pathname.startsWith('/pppoe') || location.pathname === '/plans/pppoe',
    OLTs: location.pathname.startsWith('/nms'),
    Settings: location.pathname.startsWith('/settings') || ['/nas', '/logs', '/permissions'].includes(location.pathname),
  })
  const toggleExpanded = (label: string) => {
    setExpanded((prev) => ({ ...prev, [label]: !prev[label] }))
  }
  const [profileOpen, setProfileOpen] = useState(false)
  const [passwordOpen, setPasswordOpen] = useState(false)
  const [drawerOpen, setDrawerOpen] = useState(false)
  // Desktop sidebar collapsed to an icon-only rail. Persisted so the choice
  // survives reloads — the mobile drawer is unaffected.
  const [collapsed, setCollapsed] = useState<boolean>(() => localStorage.getItem('airlink_sidebar_collapsed') === '1')
  const profileRef = useRef<HTMLDivElement>(null)

  useEffect(() => {
    localStorage.setItem('airlink_sidebar_collapsed', collapsed ? '1' : '0')
  }, [collapsed])

  useEffect(() => {
    function handleClickOutside(event: MouseEvent) {
      if (profileRef.current && !profileRef.current.contains(event.target as Node)) {
        setProfileOpen(false)
      }
    }
    document.addEventListener('mousedown', handleClickOutside)
    return () => {
      document.removeEventListener('mousedown', handleClickOutside)
    }
  }, [])

  // Close the mobile drawer whenever the route changes.
  useEffect(() => {
    setDrawerOpen(false)
  }, [location.pathname])

  // Lock body scroll while the mobile drawer is open.
  useEffect(() => {
    const original = document.body.style.overflow
    if (drawerOpen) document.body.style.overflow = 'hidden'
    return () => { document.body.style.overflow = original }
  }, [drawerOpen])

  if (!user) return null
  // A perm can be a single feature or a list — list means "any of these grants access",
  // used where one menu item now covers what used to be two separately-gated pages.
  const canAny = (perm?: string | string[]) => !perm || (Array.isArray(perm) ? perm.some((p) => can(p)) : can(perm))
  const pppoeOnly = branding.pppoe_only
  const items = NAV
    // PPPoE-only mode: drop hotspot/voucher entries (parents emptied this way are dropped below).
    .filter((n) => !(pppoeOnly && n.hotspot))
    // Wallet / GB Allocation is GB-only for resellers and sellers.
    .filter((n) => !(pppoeOnly && n.to === '/funds' && user.role !== 'admin'))
    .map((n) => (pppoeOnly && n.to === '/funds' ? { ...n, label: 'Wallet Allocation' } : n))
    .map((n) => (n.children && pppoeOnly ? { ...n, children: n.children.filter((c) => !c.hotspot) } : n))
    // Hide items the role can't access OR the permission matrix has switched off.
    .filter((n) => roleAllowed(user, n.roles) && canAny(n.perm))
    // Drop parents whose children are all hidden by role/permission.
    .filter((n) => !n.children || n.children.some((c) => roleAllowed(user, c.roles) && canAny(c.perm)))

  const doLogout = async () => {
    await logout()
    nav('/login', { replace: true })
  }

  const initials = user.name.split(' ').map((n) => n[0]).join('').slice(0, 2)

  return (
    <div className="min-h-screen bg-background md:p-4 lg:p-5 md:flex md:gap-4">
      {/* Desktop Sidebar (Fixed) */}
      <aside
        style={{ width: collapsed ? SIDEBAR_RAIL : SIDEBAR_FULL }}
        className="app-sidebar-panel app-sidebar-motion hidden md:flex flex-col shrink-0 px-3 py-4 fixed top-4 left-4 lg:left-5 h-[calc(100vh-2rem)] z-30"
      >
        {/* Mounted on the panel's edge, so it rides the collapse instead of
            jumping to a new home when the layout changes. */}
        <button
          type="button"
          onClick={() => setCollapsed((c) => !c)}
          title={collapsed ? 'Expand menu' : 'Collapse menu'}
          aria-label={collapsed ? 'Expand menu' : 'Collapse menu'}
          aria-expanded={!collapsed}
          className="absolute -right-3 top-[34px] z-40 w-6 h-6 rounded-full bg-white dark:bg-slate-800 border border-slate-200/90 dark:border-slate-700 text-slate-400 dark:text-slate-300 shadow-sm flex items-center justify-center hover:text-[#003164] dark:hover:text-sky-400 hover:border-slate-300 dark:hover:border-slate-600 hover:scale-110 active:scale-95 transition-all duration-200"
        >
          <ChevronsLeft size={13} className={`transition-transform duration-300 ease-out ${collapsed ? 'rotate-180' : ''}`} />
        </button>

        <div className="mb-4 flex items-center gap-3 py-2">
          {branding.logo_url ? (
            <img src={branding.logo_url} alt="Logo" className="shrink-0 w-10 h-10 object-contain" />
          ) : (
            <div className="bg-[#003164] text-white rounded-2xl p-2 shadow-sm shrink-0 w-10 h-10 flex items-center justify-center">
              <Wifi size={18} />
            </div>
          )}
          <div className={`app-sidebar-label ${collapsed ? 'app-sidebar-label-out' : 'app-sidebar-label-in'} min-w-0 flex-1 overflow-hidden`}>
            <p className="font-medium text-lg tracking-tight text-[#003164] dark:text-white leading-none whitespace-nowrap overflow-hidden text-ellipsis">
              {branding.property_name || 'Airlink'}
            </p>
            <p className="text-[10px] text-slate-400 dark:text-slate-500 font-medium tracking-wider mt-1 whitespace-nowrap">Billing V3.0</p>
          </div>
        </div>

        <NavList
          items={items}
          location={location}
          expanded={expanded}
          toggleExpanded={toggleExpanded}
          user={user}
          can={canAny}
          collapsed={collapsed}
          onExpandSidebar={() => setCollapsed(false)}
        />

        {/* Profile Card Dropdown Container */}
        <div ref={profileRef} className="relative mt-auto pt-2 border-t border-slate-100 dark:border-slate-800">
          {profileOpen && (
            <motion.div
              initial={{ opacity: 0, y: 10, scale: 0.95 }}
              animate={{ opacity: 1, y: 0, scale: 1 }}
              className={`absolute bottom-[calc(100%+0.5rem)] left-0 bg-white dark:bg-slate-900 border border-slate-200/80 dark:border-slate-700 rounded-[24px] shadow-2xl p-2 z-40 flex flex-col gap-1 ${
                collapsed ? 'w-56' : 'w-full'
              }`}
            >
              <ThemeToggle variant="dropdown-item" />

              <InstallAppButton onDone={() => setProfileOpen(false)} />

              {user.role === 'admin' && !impersonating && (
                <button
                  onClick={() => { setProfileOpen(false); setImpersonateOpen(true) }}
                  className="w-full flex items-center gap-3 p-2.5 rounded-xl hover:bg-slate-50 dark:hover:bg-slate-800 text-slate-700 dark:text-slate-200 hover:text-slate-900 dark:hover:text-white transition-all text-sm font-semibold text-left"
                >
                  <div className="w-8 h-8 rounded-full bg-indigo-50 dark:bg-indigo-950/50 border border-indigo-100 dark:border-indigo-900/60 text-indigo-600 dark:text-indigo-400 flex items-center justify-center shrink-0">
                    <UserCog size={14} />
                  </div>
                  Impersonate as…
                </button>
              )}

              <button
                onClick={() => {
                  setProfileOpen(false)
                  setPasswordOpen(true)
                }}
                className="w-full flex items-center gap-3 p-2.5 rounded-xl hover:bg-slate-50 dark:hover:bg-slate-800 text-slate-700 dark:text-slate-200 hover:text-slate-900 dark:hover:text-white transition-all text-sm font-semibold text-left"
              >
                <div className="w-8 h-8 rounded-full bg-rose-50 dark:bg-rose-950/50 border border-rose-100 dark:border-rose-900/60 text-rose-600 dark:text-rose-400 flex items-center justify-center shrink-0">
                  <Key size={14} />
                </div>
                Change Password
              </button>

              <button
                onClick={() => {
                  setProfileOpen(false)
                  doLogout()
                }}
                className="w-full flex items-center gap-3 p-2.5 rounded-xl hover:bg-rose-50/50 dark:hover:bg-rose-950/30 text-slate-700 dark:text-slate-200 hover:text-rose-600 dark:hover:text-rose-400 transition-all text-sm font-semibold text-left"
              >
                <div className="w-8 h-8 rounded-full bg-rose-50 dark:bg-rose-950/50 border border-rose-100 dark:border-rose-900/60 text-rose-600 dark:text-rose-400 flex items-center justify-center shrink-0">
                  <LogOut size={14} />
                </div>
                Log Out
              </button>
            </motion.div>
          )}

          <button
            onClick={() => setProfileOpen(!profileOpen)}
            title={collapsed ? `${user.name} (${user.role})` : undefined}
            className={`app-sidebar-profile w-full flex items-center gap-2.5 py-2 rounded-2xl border text-left ${
              collapsed
                ? 'px-px border-transparent bg-transparent'
                : 'px-2 border-slate-200/80 dark:border-slate-700/80 bg-white dark:bg-slate-800/80 hover:bg-slate-50 dark:hover:bg-slate-800'
            }`}
          >
            <div className="w-10 h-10 rounded-full bg-rose-50 dark:bg-rose-950/50 border border-rose-100 dark:border-rose-900/60 text-rose-700 dark:text-rose-300 flex items-center justify-center font-extrabold text-sm shrink-0 shadow-inner uppercase">
              {initials}
            </div>
            <div className={`app-sidebar-label ${collapsed ? 'app-sidebar-label-out' : 'app-sidebar-label-in'} min-w-0 flex-1 overflow-hidden`}>
              <p className="font-extrabold text-sm text-[#003164] dark:text-white truncate leading-tight select-none">{user.name}</p>
              <p className="text-[10px] text-slate-400 dark:text-slate-400 font-bold capitalize tracking-wider mt-0.5 select-none">{user.super_admin ? 'Super Admin' : user.role}</p>
            </div>
            <ChevronDown
              size={14}
              className={`app-sidebar-label ${collapsed ? 'app-sidebar-label-out' : 'app-sidebar-label-in'} text-slate-400 shrink-0 ${
                profileOpen ? 'rotate-180' : ''
              }`}
            />
          </button>
        </div>
      </aside>

      {/* Mobile top app bar */}
      <header className="md:hidden sticky top-0 z-40 bg-white/85 dark:bg-slate-900/85 backdrop-blur-xl border-b border-slate-200/70 dark:border-slate-800/70 pt-[env(safe-area-inset-top)]">
        <div className="flex items-center justify-between gap-2 px-3 h-14">
          <button
            onClick={() => setDrawerOpen(true)}
            aria-label="Open menu"
            className="w-10 h-10 flex items-center justify-center rounded-2xl border border-slate-200/80 dark:border-slate-700 bg-white dark:bg-slate-800 text-[#003164] dark:text-sky-400 active:scale-95 transition-transform"
          >
            <Menu size={20} />
          </button>

          <div className="flex items-center gap-2">
            {branding.logo_url ? (
              <img src={branding.logo_url} alt="Logo" className="shrink-0 w-7 h-7 object-contain" />
            ) : (
              <div className="bg-[#003164] text-white rounded-xl p-1 shadow-sm w-7 h-7 flex items-center justify-center">
                <Wifi size={14} />
              </div>
            )}
            <p className="font-medium text-base tracking-tight text-[#003164] dark:text-white leading-none">{branding.property_name || 'Airlink'}</p>
          </div>

          {/* Header Controls: Theme toggle & Balances */}
          <div className="flex items-center gap-1.5 select-none min-w-0">
            <ThemeToggle variant="icon" className="w-8 h-8 rounded-xl border border-slate-200/80 dark:border-slate-700 bg-white dark:bg-slate-800 text-slate-600 dark:text-slate-300 flex items-center justify-center shrink-0 active:scale-95 transition-transform" />

            {user.role !== 'seller' && (
              <div className="bg-gradient-to-r from-emerald-50 to-teal-50 dark:from-emerald-950/40 dark:to-teal-950/30 border border-emerald-200/80 dark:border-emerald-800/60 rounded-xl px-2 h-8 flex items-center gap-1 text-[11px] shadow-2xs shrink-0">
                <WalletIcon size={12} className="text-emerald-600 dark:text-emerald-400 shrink-0" />
                <span className="font-extrabold text-emerald-950 dark:text-emerald-300 whitespace-nowrap">{rs(user.wallet_balance)}</span>
              </div>
            )}
            {!branding.pppoe_only && (
              <div className="bg-gradient-to-r from-purple-50 to-indigo-50 dark:from-purple-950/40 dark:to-indigo-950/30 border border-purple-200/80 dark:border-purple-800/60 rounded-xl px-2 h-8 flex items-center gap-1 text-[11px] shadow-2xs shrink-0">
                <Database size={12} className="text-purple-600 dark:text-purple-400 shrink-0" />
                <span className="font-extrabold text-purple-950 dark:text-purple-300 whitespace-nowrap">{gb(user.gb_balance)}</span>
              </div>
            )}
          </div>
        </div>
      </header>

      {/* Mobile drawer + backdrop */}
      <AnimatePresence>
        {drawerOpen && (
          <motion.div
            key="backdrop"
            initial={{ opacity: 0 }}
            animate={{ opacity: 1 }}
            exit={{ opacity: 0 }}
            transition={{ duration: 0.2 }}
            onClick={() => setDrawerOpen(false)}
            className="md:hidden fixed inset-0 z-50 bg-slate-950/40 backdrop-blur-sm"
          />
        )}
        {drawerOpen && (
          <motion.aside
            key="drawer"
            initial={{ x: '-100%' }}
            animate={{ x: 0 }}
            exit={{ x: '-100%' }}
            transition={{ type: 'tween', duration: 0.26, ease: 'easeOut' }}
            className="md:hidden fixed top-0 left-0 z-[60] h-[100dvh] w-[82%] max-w-xs bg-white dark:bg-slate-900 border-r border-slate-200 dark:border-slate-800 shadow-2xl flex flex-col p-4 pt-[calc(1rem+env(safe-area-inset-top))] pb-[calc(1rem+env(safe-area-inset-bottom))]"
          >
              <div className="flex items-center justify-between mb-4">
                <div className="flex items-center gap-3 px-1">
                  {branding.logo_url ? (
                    <img src={branding.logo_url} alt="Logo" className="shrink-0 w-10 h-10 object-contain" />
                  ) : (
                    <div className="bg-[#003164] text-white rounded-2xl p-2 shadow-sm shrink-0 w-10 h-10 flex items-center justify-center">
                      <Wifi size={18} />
                    </div>
                  )}
                  <div>
                    <p className="font-medium text-lg tracking-tight text-[#003164] dark:text-white leading-none">{branding.property_name || 'Airlink'}</p>
                    <p className="text-[10px] text-slate-400 dark:text-slate-500 font-medium tracking-wider mt-1">Billing V3.0</p>
                  </div>
                </div>
                <button
                  onClick={() => setDrawerOpen(false)}
                  aria-label="Close menu"
                  className="w-9 h-9 flex items-center justify-center rounded-full border border-slate-200 dark:border-slate-700 text-slate-500 dark:text-slate-400 active:scale-95 transition-transform"
                >
                  <X size={18} />
                </button>
              </div>

              <NavList
                items={items}
                location={location}
                expanded={expanded}
                toggleExpanded={toggleExpanded}
                user={user}
                can={canAny}
                onNavigate={() => setDrawerOpen(false)}
              />

              {/* Drawer profile & actions */}
              <div className="mt-3 pt-3 border-t border-slate-100 dark:border-slate-800 flex flex-col gap-2">
                <div className="flex items-center gap-2.5 p-2 rounded-2xl border border-slate-200/80 dark:border-slate-700/80 bg-white dark:bg-slate-800">
                  <div className="w-10 h-10 rounded-full bg-rose-50 dark:bg-rose-950/50 border border-rose-100 dark:border-rose-900/60 text-rose-700 dark:text-rose-300 flex items-center justify-center font-extrabold text-sm shrink-0 shadow-inner uppercase">
                    {initials}
                  </div>
                  <div className="min-w-0 flex-1">
                    <p className="font-extrabold text-sm text-[#003164] dark:text-white break-words leading-tight">{user.name}</p>
                    <p className="text-[10px] text-slate-400 dark:text-slate-400 font-bold capitalize tracking-wider mt-0.5">{user.super_admin ? 'Super Admin' : user.role}</p>
                  </div>
                </div>

                <InstallAppButton variant="compact" onDone={() => setDrawerOpen(false)} />
                <ThemeToggle variant="dropdown-item" className="border border-slate-200/80 dark:border-slate-700/80 bg-white dark:bg-slate-800" />
                <div className="grid grid-cols-2 gap-2">
                  <button
                    onClick={() => { setDrawerOpen(false); setPasswordOpen(true) }}
                    className="flex items-center justify-center gap-2 p-2.5 rounded-xl border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-800 text-slate-700 dark:text-slate-200 text-xs font-bold active:scale-95 transition-transform"
                  >
                    <Key size={14} className="text-rose-500" /> Password
                  </button>
                  <button
                    onClick={() => { setDrawerOpen(false); doLogout() }}
                    className="flex items-center justify-center gap-2 p-2.5 rounded-xl border border-rose-100 dark:border-rose-950/60 bg-rose-50/50 dark:bg-rose-950/30 text-rose-600 dark:text-rose-400 text-xs font-bold active:scale-95 transition-transform"
                  >
                    <LogOut size={14} /> Log Out
                  </button>
                </div>
              </div>
            </motion.aside>
        )}
      </AnimatePresence>

      {/* Main */}
      {/* The offset is a CSS variable so it only applies from md up (the drawer
          layout below md keeps a zero margin) while still transitioning on the
          same curve as the panel edge. */}
      <div
        style={{ ['--app-sidebar-offset' as string]: collapsed ? CONTENT_OFFSET_RAIL : CONTENT_OFFSET_FULL } as React.CSSProperties}
        className="app-content-motion flex-1 min-w-0 max-w-full overflow-x-clip px-3 pb-[calc(1rem+env(safe-area-inset-bottom))] sm:px-4 md:p-0 md:ml-[var(--app-sidebar-offset)]"
      >
        {impersonating && user.role !== 'admin' && (
          <div className="mb-3 flex items-center justify-between gap-3 rounded-2xl bg-amber-50 dark:bg-amber-950/40 border border-amber-200 dark:border-amber-900 px-4 py-2 text-xs font-semibold text-amber-900 dark:text-amber-200">
            <span>Impersonating {user.name} ({user.role})</span>
            <button type="button" onClick={async () => { await stopImpersonating(); nav('/', { replace: true }) }}
              className="px-3 py-1 rounded-lg bg-amber-500 text-white font-bold cursor-pointer">Return to admin</button>
          </div>
        )}
        <motion.main initial={{ opacity: 0, y: 12 }} animate={{ opacity: 1, y: 0 }} transition={{ duration: 0.3 }}>
          <Outlet />
        </motion.main>
      </div>

      <ImpersonateModal open={impersonateOpen} onClose={() => setImpersonateOpen(false)} />
      <ChangePasswordModal open={passwordOpen} onClose={() => setPasswordOpen(false)} />
    </div>
  )
}
