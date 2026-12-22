import { useQuery } from '@tanstack/react-query'
import { api } from './api'
import type { HaState } from './haGating'

export interface HaSnapshot {
  state: HaState | null
  status: { state?: string; stale?: boolean; message?: string; action?: string } | null
  history: string[]
  message?: string
}

/** The one HA state query (shared by the HA page and the app-wide frozen screen), polled every 10 s. */
export function useHaState(enabled = true) {
  return useQuery<HaSnapshot>({
    queryKey: ['ha-state'],
    queryFn: async () => (await api.get('/ha/state')).data.data,
    refetchInterval: 10_000,
    enabled,
  })
}
