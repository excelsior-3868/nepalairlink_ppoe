import { Lock, ShieldX } from 'lucide-react'

interface SessionFlags {
  is_walled_garden?: boolean
  is_stale_session?: boolean
  voucher_status?: string
}

const label = (status?: string) => {
  const s = (status || 'inactive').replace(/_/g, ' ')
  return s.charAt(0).toUpperCase() + s.slice(1)
}

/**
 * Small badge next to an online session's username:
 * - walled garden: an expired PPPoE account let in on the restricted profile,
 *   so it can reach only the payment page. Expected, shown in calm blue.
 * - otherwise, an account that is not active but still online with normal
 *   access (the disconnect didn't happen). Shows the account's real status.
 */
export function SessionStatusBadge({ s }: { s: SessionFlags }) {
  if (s.is_walled_garden) {
    return (
      <span
        className="inline-flex items-center gap-1 px-1.5 py-0.5 rounded-full text-[9px] font-bold bg-sky-50 text-sky-700 border border-sky-200 dark:bg-sky-950/40 dark:text-sky-300 dark:border-sky-800"
        title="Expired account in the walled garden: it can reach only the payment page until the customer renews."
      >
        <Lock size={9} className="shrink-0" />
        Walled garden
      </span>
    )
  }
  if (s.is_stale_session) {
    return (
      <span
        className="inline-flex items-center gap-1 px-1.5 py-0.5 rounded-full text-[9px] font-bold bg-rose-50 text-rose-700 border border-rose-200 dark:bg-rose-950/40 dark:text-rose-300 dark:border-rose-800"
        title={`Account is ${label(s.voucher_status).toLowerCase()} but still online with normal access. Disconnect it if the router hasn't dropped it.`}
      >
        <ShieldX size={9} className="shrink-0" />
        {label(s.voucher_status)}
      </span>
    )
  }
  return null
}
