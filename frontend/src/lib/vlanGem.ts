import type { Olt } from './nmsApi'

/** One synced service-port, as returned by /olts/:id/inventory/service-ports. */
export interface ServicePortRec {
  vlan: number
  gem: number
  flow_type?: string | null
  flow_para?: string | null
}

const isUntagged = (r: ServicePortRec) => `${r.flow_type ?? ''} ${r.flow_para ?? ''}`.toLowerCase().includes('untag')

/** The GEM port most synced service-ports use for this VLAN in this tag mode; null when none do. */
export function mostUsedGem(ports: ServicePortRec[], vlan: number, untagged: boolean): { gem: number; count: number } | null {
  const counts = new Map<number, number>()
  for (const r of ports) {
    if (Number(r.vlan) !== vlan || isUntagged(r) !== untagged) continue
    const gem = Number(r.gem)
    counts.set(gem, (counts.get(gem) ?? 0) + 1)
  }
  let best: { gem: number; count: number } | null = null
  for (const [gem, count] of counts) {
    if (!best || count > best.count || (count === best.count && gem < best.gem)) best = { gem, count }
  }
  return best
}

/** The GEM port configured on the OLT for this tag mode. */
export function deviceGem(olt: Olt | undefined, untagged: boolean): number {
  return (untagged ? olt?.gem_port_untagged ?? olt?.gem_port : olt?.gem_port) ?? 1
}

/** GEM to pre-fill: the OLT's own setting for its default VLAN, otherwise what the VLAN's other ONTs use. */
export function gemFor(olt: Olt | undefined, ports: ServicePortRec[], vlan: string, untagged: boolean): string {
  const v = Number(vlan)
  const used = v === Number(olt?.vlan ?? 100) ? null : mostUsedGem(ports, v, untagged)
  return String(used?.gem ?? deviceGem(olt, untagged))
}
