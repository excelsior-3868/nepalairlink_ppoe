// Pure gating rules for Settings -> High Availability. Each returns null when the
// action is allowed, or the first failing reason. Kept free of React so they can be tested alone.

export interface HaOrphan { name: string; reviewed_by: string | null }

export interface HaState {
  site: 'local' | 'vps'
  role: string
  peer_role: string
  primary: 'local' | 'vps' | 'unknown'
  since: string | null
  replication: { lag_s: number | null; io?: string; sql?: string } | null
  tunnel_up: boolean
  /** configured: false = no MikroTik login in ha.env yet (before the cut-over); absent = configured. */
  mikrotik: { configured?: boolean; reachable: boolean; radius_order: string[] }
  last_takeover: { at: string; reason: string } | null
  orphans: HaOrphan[]
  frozen?: boolean
  frozen_at?: string | null
  /** Request actions this node's agent carries out (HA_AGENT_ACTIONS); absent = not reported. */
  actions_allowed?: string[]
  generated_at: string
}

export const PHRASE_SWITCH_TO_LOCAL = 'SWITCH TO LOCAL'
export const PHRASE_TAKE_OVER = 'TAKE OVER'
export const PHRASE_FREEZE = 'FREEZE VPS'
export const PHRASE_UNFREEZE = 'UNFREEZE VPS'

export const NOT_YET_CUT_OVER = 'Available after cut-over'

/** False only when the state lists the allowed actions and this one is not among them. */
export function actionAllowed(s: HaState, action: string): boolean {
  return !Array.isArray(s.actions_allowed) || s.actions_allowed.includes(action)
}

export function switchToLocalBlocker(s: HaState): string | null {
  if (!actionAllowed(s, 'switch_to_local')) return NOT_YET_CUT_OVER
  if (s.site !== 'vps' || s.role !== 'primary') return 'The VPS is not the primary'
  if (s.frozen) return 'The VPS is frozen: Unfreeze first, or use the runbook'
  if (s.peer_role !== 'standby') return 'The Local server is not a standby'
  if (s.replication?.lag_s !== 0) return 'Replication is not caught up'
  if (!s.tunnel_up) return 'The tunnel is down'
  if (s.mikrotik.configured === false) return 'The MikroTik is not configured'
  if (!s.mikrotik.reachable) return 'The MikroTik is not reachable'
  if (!s.orphans.every((o) => o.reviewed_by)) return 'Review saved writes first'
  return null
}

export function takeOverBlocker(s: HaState): string | null {
  if (!actionAllowed(s, 'take_over')) return NOT_YET_CUT_OVER
  if (s.site !== 'local' || s.role !== 'primary') return 'The Local server is not the primary'
  if (s.peer_role !== 'secondary') return 'The VPS is not a secondary'
  if (s.replication?.lag_s !== 0) return 'The VPS replica is not caught up'
  return null
}

export function freezeBlocker(s: HaState): string | null {
  if (s.site !== 'vps') return 'Freeze is only available on the VPS'
  if (s.role !== 'primary') return 'The VPS is not the primary'
  if (s.frozen) return 'The VPS is already frozen'
  return null
}

export function unfreezeBlocker(s: HaState): string | null {
  if (s.site !== 'vps') return 'Unfreeze is only available on the VPS'
  if (!s.frozen) return 'The VPS is not frozen'
  return null
}

/** Status line text for the router. */
export function mikrotikLabel(s: HaState): string {
  if (s.mikrotik.configured === false) return 'not configured'
  return s.mikrotik.reachable ? 'reachable' : 'not reachable'
}

/** Confirm is allowed only on an exact phrase and a 6-digit authenticator code. */
export function confirmReady(input: string, phrase: string, code: string): boolean {
  return input === phrase && /^\d{6}$/.test(code)
}
