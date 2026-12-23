import { createContext, useContext, useEffect, useState, ReactNode } from 'react'
import { api } from './api'
import { invalidateCache } from './cache'

export type Role = 'super_admin' | 'admin' | 'reseller' | 'seller'

export interface AuthUser {
  id: number
  name: string
  username: string
  email: string | null
  role: Role
  parent_id: number | null
  wallet_balance: string
  gb_balance: string
  gb_reserved?: number | string
  gb_allowable?: number | string
  status: string
  must_reset_password: boolean
  permissions: Record<string, boolean>
  totp_enabled?: boolean
  /** True for the Super Admin. Its `role` is shown to the UI as 'admin' so it sees every Admin screen. */
  super_admin?: boolean
}

/** The server's super_admin role is mapped to 'admin' for the UI, keeping a flag for Super Admin-only screens. */
export function normalizeUser(u: AuthUser): AuthUser {
  return (u.role as string) === 'super_admin' ? { ...u, role: 'admin', super_admin: true } : u
}

/** Is this user allowed by a menu/route role list? 'super_admin' entries match only the Super Admin. */
export function roleAllowed(user: { role: Role; super_admin?: boolean } | null | undefined, roles?: Role[]): boolean {
  if (!roles) return true
  if (!user) return false
  return roles.includes(user.role) || (!!user.super_admin && roles.includes('super_admin'))
}

export type LoginResult =
  | { status: 'ok' }
  | { status: '2fa'; challenge: string; enrollRequired: boolean }

export interface TwoFactorResult {
  token: string
  user: AuthUser
  recoveryCodes: string[] | null
}

interface AuthState {
  user: AuthUser | null
  loading: boolean
  login: (username: string, password: string, recaptchaToken?: string) => Promise<LoginResult>
  verifyTwoFactor: (challenge: string, code: string) => Promise<TwoFactorResult>
  completeLogin: (token: string, user: AuthUser) => void
  logout: () => Promise<void>
  impersonating: boolean
  impersonate: (userId: number) => Promise<void>
  stopImpersonating: () => Promise<void>
  refresh: () => Promise<void>
  can: (feature?: string) => boolean
}

const AuthContext = createContext<AuthState>(null as any)

export function AuthProvider({ children }: { children: ReactNode }) {
  const [user, setUser] = useState<AuthUser | null>(null)
  const [loading, setLoading] = useState(true)
  const [impersonating, setImpersonating] = useState(!!localStorage.getItem('airlink_admin_token'))

  const refresh = async () => {
    if (!localStorage.getItem('airlink_token')) {
      setUser(null)
      setLoading(false)
      return
    }
    try {
      const { data } = await api.get('/me')
      // Admins can never be impersonated, so an admin session means any saved
      // admin token is stale — clear it so the impersonation flag can't stick.
      if (data.data?.role === 'admin') {
        localStorage.removeItem('airlink_admin_token')
        setImpersonating(false)
      }
      setUser(normalizeUser(data.data))
    } catch {
      setUser(null)
    } finally {
      setLoading(false)
    }
  }

  useEffect(() => {
    refresh()
  }, [])

  // A normal sign-in always ends any impersonation (and drops a stale saved admin token).
  const completeLogin = (token: string, nextUser: AuthUser) => {
    localStorage.removeItem('airlink_admin_token')
    setImpersonating(false)
    applyLogin(token, nextUser)
  }

  const applyLogin = (token: string, nextUser: AuthUser) => {
    // The page-data cache (lib/cache.ts) keys entries by resource name only, not
    // by user — without this, switching accounts without a full reload would
    // flash the previous user's cached dashboard/lists (wrong balances, wrong
    // role's cards) until each query's staleTime happened to expire.
    invalidateCache()
    localStorage.setItem('airlink_token', token)
    setUser(normalizeUser(nextUser))
  }

  const login = async (username: string, password: string, recaptchaToken?: string): Promise<LoginResult> => {
    const { data } = await api.post('/login', { username, password, recaptcha_token: recaptchaToken })
    if (data.data.requires_2fa) {
      return { status: '2fa', challenge: data.data.challenge, enrollRequired: !!data.data.enroll_required }
    }
    completeLogin(data.data.token, data.data.user)
    return { status: 'ok' }
  }

  // Second step. Does not sign in by itself: when the user just enrolled, the caller
  // must show the recovery codes first and then call completeLogin.
  const verifyTwoFactor = async (challenge: string, code: string): Promise<TwoFactorResult> => {
    const { data } = await api.post('/login/2fa/verify', { challenge, code })
    return { token: data.data.token, user: data.data.user, recoveryCodes: data.data.recovery_codes ?? null }
  }

  const impersonate = async (userId: number) => {
    const adminToken = localStorage.getItem('airlink_token')
    const { data } = await api.post(`/admin/impersonate/${userId}`)
    if (adminToken) localStorage.setItem('airlink_admin_token', adminToken)
    setImpersonating(true)
    applyLogin(data.data.token, data.data.user)
  }

  const stopImpersonating = async () => {
    const adminToken = localStorage.getItem('airlink_admin_token')
    try { await api.post('/logout') } catch { /* ignore */ }
    localStorage.removeItem('airlink_admin_token')
    setImpersonating(false)
    invalidateCache()
    if (adminToken) {
      localStorage.setItem('airlink_token', adminToken)
      await refresh()
    } else {
      localStorage.removeItem('airlink_token')
      setUser(null)
    }
  }

  const logout = async () => {
    localStorage.removeItem('airlink_admin_token')
    setImpersonating(false)
    try {
      await api.post('/logout')
    } catch {
      /* ignore */
    }
    localStorage.removeItem('airlink_token')
    setUser(null)
    invalidateCache()
  }

  // Feature-level gate driven by the server permission matrix. No feature => always
  // allowed. If permissions are missing (legacy token), fall back to allowed so the
  // menu still renders and role checks remain the effective guard.
  const can = (feature?: string) => {
    if (!feature) return true
    if (!user?.permissions) return true
    return user.permissions[feature] === true
  }

  return <AuthContext.Provider value={{ user, loading, login, verifyTwoFactor, completeLogin, logout, impersonating, impersonate, stopImpersonating, refresh, can }}>{children}</AuthContext.Provider>
}

export const useAuth = () => useContext(AuthContext)
