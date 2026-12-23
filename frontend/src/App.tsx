import { useSyncExternalStore } from 'react'
import { Navigate, Route, Routes, Link, useLocation } from 'react-router-dom'
import { Lock, Snowflake } from 'lucide-react'
import { frozenSeenStore } from './lib/api'
import { useHaState } from './lib/haState'
import { Role, roleAllowed, useAuth } from './lib/auth'
import { useBranding } from './lib/branding'
import AppShell from './layouts/AppShell'
import Login from './pages/Login'
import Dashboard from './pages/Dashboard'
import HotspotPlans from './pages/HotspotPlans'
import PppoePlans from './pages/PppoePlans'
import Bandwidths from './pages/Bandwidths'
import Users from './pages/Users'
import AdminAccounts from './pages/AdminAccounts'
import PackageApprovals from './pages/PackageApprovals'
import FundAllocation from './pages/FundAllocation'
import Transactions from './pages/Transactions'
import Vouchers from './pages/Vouchers'
import Nas from './pages/Nas'
import LoginLogs from './pages/LoginLogs'
import Permissions from './pages/Permissions'
import SystemLoad from './pages/SystemLoad'
import VoucherGenerator from './pages/VoucherGenerator'
import VoucherCardDesigner from './pages/VoucherCardDesigner'
import RadiusLogs from './pages/RadiusLogs'
import SeasonDuration from './pages/SeasonDuration' // force rebuild to resolve import
import SalesLedger from './pages/SalesLedger'
import ExpensesLedger from './pages/ExpensesLedger'
import Ledger from './pages/Ledger'
import ResellerSnapshot from './pages/ResellerSnapshot'
import ApiTokens from './pages/ApiTokens'
import FinancialDashboard from './pages/FinancialDashboard'
import ChartOfAccounts from './pages/ChartOfAccounts'
import PaymentMethods from './pages/PaymentMethods'
import OnlineUsers from './pages/OnlineUsers'
import PppoeCustomers from './pages/PppoeCustomers'
import BrandingSettings from './pages/BrandingSettings'
import SecuritySettings from './pages/SecuritySettings'
import DeploymentGuide from './pages/DeploymentGuide'
import HighAvailability from './pages/HighAvailability'
import PppoeSalesSummary from './pages/PppoeSalesSummary'
import PppoeCommissionSummary from './pages/PppoeCommissionSummary'
import Monitoring from './pages/Monitoring'
import NmsDashboard from './pages/nms/NmsDashboard'
import NmsDevices from './pages/nms/NmsDevices'
import NmsDeviceDetail from './pages/nms/NmsDeviceDetail'
import NmsAlerts from './pages/nms/NmsAlerts'
import NmsRegisteredOnts from './pages/nms/NmsRegisteredOnts'
import NmsOntDetail from './pages/nms/NmsOntDetail'
import NmsProvisioning from './pages/nms/NmsProvisioning'
import NmsAlertingSettings from './pages/nms/NmsAlertingSettings'
import NmsAudit from './pages/nms/NmsAudit'



function Protected({ children }: { children: JSX.Element }) {
  const { user, loading } = useAuth()
  if (loading) return null
  if (!user) return <Navigate to="/login" replace />
  return children
}

function FrozenScreen({ canManage }: { canManage: boolean }) {
  const { logout } = useAuth()
  return (
    <div className="min-h-screen flex flex-col items-center justify-center text-center gap-3 px-6">
      <div className="w-16 h-16 rounded-2xl bg-sky-50 border border-sky-100 text-sky-500 flex items-center justify-center">
        <Snowflake size={26} />
      </div>
      <h2 className="text-xl font-extrabold text-slate-800 dark:text-white">System frozen for migration</h2>
      <p className="text-sm text-slate-500 max-w-sm">
        Changes are paused while the system moves to another server. Subscriber internet is not affected.
      </p>
      <div className="flex gap-2 mt-2">
        {canManage ? (
          <Link to="/settings/high-availability" className="btn-primary py-2 px-5 rounded-2xl font-bold">High Availability settings</Link>
        ) : (
          <button type="button" onClick={() => location.reload()} className="btn-primary py-2 px-5 rounded-2xl font-bold cursor-pointer">Try again</button>
        )}
        <button type="button" onClick={() => { void logout() }} className="py-2 px-5 rounded-2xl font-bold border border-slate-200 text-slate-700 dark:border-slate-700 dark:text-slate-200 cursor-pointer">Sign out</button>
      </div>
    </div>
  )
}

// While the VPS is frozen the shell is not mounted at all (nginx would 503 its API calls), so only the
// HA page stays reachable. Admins with the HA permission learn it from the shared ha-state query;
// everyone else from the first 503 "VPS frozen for migration" any request gets.
function FrozenGate({ children }: { children: JSX.Element }) {
  const { user, can } = useAuth()
  const { pathname } = useLocation()
  const canManage = !!user?.super_admin && can('manage_high_availability')
  const { data, isLoading } = useHaState(canManage)
  const seen = useSyncExternalStore(frozenSeenStore.subscribe, frozenSeenStore.get)
  if (canManage && isLoading) return null
  const frozen = canManage ? data?.state?.frozen === true : seen
  if (frozen && pathname !== '/settings/high-availability') return <FrozenScreen canManage={canManage} />
  return children
}

function AccessDenied() {
  return (
    <div className="flex flex-col items-center justify-center text-center py-24 gap-3">
      <div className="w-16 h-16 rounded-2xl bg-rose-50 border border-rose-100 text-rose-500 flex items-center justify-center">
        <Lock size={26} />
      </div>
      <h2 className="text-xl font-extrabold text-slate-800">Access Restricted</h2>
      <p className="text-sm text-slate-500 max-w-sm">
        You do not have permission to view this page. This access is controlled by system policy.
      </p>
      <Link to="/" className="btn-primary py-2 px-5 rounded-2xl font-bold mt-2">Back to Dashboard</Link>
    </div>
  )
}

// Route-level gate — mirrors the sidebar's role/permission rules so a direct URL
// cannot bypass a hidden menu item.
// `hotspot` marks a hotspot/voucher-only route: it is redirected away when the
// system is set to PPPoE only (Settings → Branding).
function Guard({ perm, roles, hotspot, children }: { perm?: string | string[]; roles?: Role[]; hotspot?: boolean; children: JSX.Element }) {
  const { user, can } = useAuth()
  const { branding, loading } = useBranding()
  if (!user) return null
  if (hotspot) {
    if (loading) return null
    if (branding.pppoe_only) return <Navigate to="/pppoe/customers" replace />
  }
  const roleOk = roleAllowed(user, roles)
  // A perm list means "any of these grants access" — used where one page now covers
  // what used to be two separately-gated routes.
  const permOk = !perm || (Array.isArray(perm) ? perm.some((p) => can(p)) : can(perm))
  if (!roleOk || !permOk) return <AccessDenied />
  return children
}

function PlansIndex() {
  const { branding, loading } = useBranding()
  if (loading) return null
  return <Navigate to={branding.pppoe_only ? '/plans/pppoe' : '/plans/hotspot'} replace />
}

export default function App() {
  return (
    <Routes>
      <Route path="/login" element={<Login />} />
      <Route
        element={
          <Protected>
            <FrozenGate>
              <AppShell />
            </FrozenGate>
          </Protected>
        }
      >
        <Route path="/" element={<Guard perm="dashboard"><Dashboard /></Guard>} />
        <Route path="/financial-dashboard" element={<Guard roles={['admin', 'reseller', 'seller']}><FinancialDashboard /></Guard>} />
        {/* Renamed and moved under PPPoE. The page is PPPoE-only now, so it
            follows the same admin + reseller gate as the rest of that menu. */}
        <Route path="/sales-summary" element={<Navigate to="/pppoe/sales-summary" replace />} />
        <Route path="/online-users" element={<Guard roles={['admin', 'reseller', 'seller']}><OnlineUsers /></Guard>} />
        <Route path="/pppoe" element={<Navigate to="/pppoe/customers" replace />} />
        <Route path="/pppoe/customers" element={<Guard perm="view_pppoe" roles={['admin', 'reseller']}><PppoeCustomers /></Guard>} />
        <Route path="/pppoe/sales-summary" element={<Guard perm="view_pppoe" roles={['admin', 'reseller']}><PppoeSalesSummary /></Guard>} />
        <Route path="/pppoe/commission-summary" element={<Guard perm="view_pppoe" roles={['admin', 'reseller']}><PppoeCommissionSummary /></Guard>} />
        <Route path="/plans" element={<PlansIndex />} />
        <Route path="/plans/hotspot" element={<Guard perm="view_plans" hotspot><HotspotPlans /></Guard>} />
        <Route path="/plans/pppoe" element={<Guard perm="view_plans" roles={['super_admin', 'admin', 'reseller']}><PppoePlans /></Guard>} />
        <Route path="/plans/bandwidth" element={<Guard perm="view_plans"><Bandwidths /></Guard>} />
        <Route path="/package-approvals" element={<Guard roles={['super_admin']}><PackageApprovals /></Guard>} />
        <Route path="/admins" element={<Guard roles={['super_admin']}><AdminAccounts /></Guard>} />
        <Route path="/resellers" element={<Guard perm="view_resellers" roles={['admin']}><Users role="reseller" /></Guard>} />
        <Route path="/resellers/:id/snapshot" element={<Guard perm="view_resellers" roles={['admin']}><ResellerSnapshot /></Guard>} />
        <Route path="/sellers" element={<Guard perm="view_sellers" roles={['admin', 'reseller']} hotspot><Users role="seller" /></Guard>} />
        <Route path="/wallet" element={<Guard roles={['admin', 'reseller', 'seller']}><FundAllocation defaultTab="wallet" /></Guard>} />
        <Route path="/gb" element={<Guard roles={['admin', 'reseller', 'seller']} hotspot><FundAllocation defaultTab="gb" /></Guard>} />
        <Route path="/funds" element={<Guard roles={['admin', 'reseller', 'seller']}><FundAllocation /></Guard>} />
        <Route path="/ledger" element={<Guard roles={['admin', 'reseller', 'seller']}><Ledger /></Guard>} />
        <Route path="/accounts/sales" element={<Navigate to="/ledger?tab=sales" replace />} />
        <Route path="/accounts/expenses" element={<Navigate to="/ledger?tab=expenses" replace />} />
        <Route path="/transactions" element={<Navigate to="/ledger?tab=transactions" replace />} />
        <Route path="/vouchers" element={<Guard perm={['generate_voucher', 'reports']} hotspot><Vouchers /></Guard>} />
        <Route path="/vouchers/generate" element={<Guard perm="generate_voucher" hotspot><VoucherGenerator /></Guard>} />
        <Route path="/reports" element={<Navigate to="/vouchers?tab=vouchers" replace />} />
        <Route path="/diagnostics" element={<Guard roles={['admin', 'reseller', 'seller']}><RadiusLogs /></Guard>} />
        <Route path="/monitoring" element={<Guard roles={['super_admin']}><Monitoring /></Guard>} />
        <Route path="/nas" element={<Guard perm="view_settings" roles={['super_admin']}><Nas /></Guard>} />
        <Route path="/logs" element={<Guard perm="view_settings" roles={['super_admin']}><LoginLogs /></Guard>} />
        <Route path="/permissions" element={<Guard perm="view_settings" roles={['super_admin']}><Permissions /></Guard>} />
        <Route path="/settings" element={<Navigate to="/settings/branding" replace />} />
        <Route path="/settings/branding" element={<Guard roles={['super_admin']}><BrandingSettings /></Guard>} />
        <Route path="/settings/security" element={<Guard roles={['super_admin']}><SecuritySettings /></Guard>} />
        <Route path="/settings/payment-methods" element={<Guard perm="view_settings" roles={['super_admin']}><PaymentMethods /></Guard>} />
        <Route path="/settings/chart-of-accounts" element={<Guard roles={['super_admin']}><ChartOfAccounts /></Guard>} />
        <Route path="/settings/system-load" element={<Guard perm="view_settings" roles={['super_admin']}><SystemLoad /></Guard>} />
        <Route path="/settings/voucher-card" element={<Guard roles={['super_admin']} hotspot><VoucherCardDesigner /></Guard>} />
        <Route path="/settings/api-tokens" element={<Guard perm="manage_api_tokens" roles={['super_admin']}><ApiTokens /></Guard>} />
        <Route path="/settings/seasons" element={<Guard perm="view_settings" roles={['super_admin']}><SeasonDuration /></Guard>} />
        <Route path="/settings/deployment" element={<Guard perm="view_settings" roles={['super_admin']}><DeploymentGuide /></Guard>} />
        <Route path="/settings/high-availability" element={<Guard perm="manage_high_availability" roles={['super_admin']}><HighAvailability /></Guard>} />

        {/* NMS Network Management System */}
        <Route path="/nms" element={<Navigate to="/nms/devices" replace />} />
        <Route path="/nms/dashboard" element={<Guard perm="view_olts" roles={['admin', 'reseller']}><NmsDashboard /></Guard>} />
        <Route path="/nms/devices" element={<Guard perm="view_olts" roles={['admin', 'reseller']}><NmsDevices /></Guard>} />
        <Route path="/nms/devices/:id" element={<Guard perm="view_olts" roles={['admin', 'reseller']}><NmsDeviceDetail /></Guard>} />
        <Route path="/nms/alerts" element={<Guard roles={['admin', 'reseller']}><NmsAlerts /></Guard>} />
        <Route path="/nms/registered-onts" element={<Guard perm="view_registered_onts" roles={['admin', 'reseller']}><NmsRegisteredOnts /></Guard>} />
        <Route path="/nms/onts/:oltId/:ontId" element={<Guard perm="view_registered_onts" roles={['admin', 'reseller']}><NmsOntDetail /></Guard>} />
        <Route path="/nms/provisioning" element={<Guard perm="olt_provisioning" roles={['admin', 'reseller']}><NmsProvisioning /></Guard>} />
        <Route path="/nms/settings" element={<Guard perm="manage_olts" roles={['admin']}><NmsAlertingSettings /></Guard>} />
        <Route path="/nms/audit" element={<Guard perm="view_olt_audit_log" roles={['admin', 'reseller']}><NmsAudit /></Guard>} />
      </Route>

      <Route path="*" element={<Navigate to="/" replace />} />
    </Routes>
  )
}

