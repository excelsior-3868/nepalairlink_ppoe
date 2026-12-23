import { useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import { ChevronDown } from 'lucide-react'
import { nmsApi, Olt } from '../../lib/nmsApi'
import { gemFor, mostUsedGem, ServicePortRec } from '../../lib/vlanGem'
import { Field, inputCls } from './NmsUi'

interface VlanRec {
  vlan_id: number
  vlan_type: string
  serv_ports: number | null
}

export function useServicePorts(oltId: number): ServicePortRec[] {
  const q = useQuery({
    queryKey: ['inv', oltId, 'service-ports'],
    queryFn: async () => (await nmsApi.get<ServicePortRec[]>(`/olts/${oltId}/inventory/service-ports`)).data,
    enabled: !!oltId,
  })
  return q.data ?? []
}

const digits = (s: string) => s.replace(/\D/g, '').slice(0, 4)

/** Service VLAN (pick from the OLT's synced VLANs or type one) and GEM port, for both provisioning wizards. */
export function VlanGemFields({
  olt,
  vlan,
  gem,
  untagged,
  onChange,
}: {
  olt: Olt | undefined
  vlan: string
  gem: string
  untagged: boolean
  onChange: (p: { vlan?: string; gem?: string }) => void
}) {
  const oltId = olt?.id ?? 0
  const ports = useServicePorts(oltId)
  const vlansQuery = useQuery({
    queryKey: ['inv', oltId, 'vlans'],
    queryFn: async () => (await nmsApi.get<VlanRec[]>(`/olts/${oltId}/inventory/vlans`)).data,
    enabled: !!oltId,
  })
  const vlans = vlansQuery.data ?? []
  const [open, setOpen] = useState(false)
  const [filter, setFilter] = useState('') // only what was typed since opening, so the full list shows first

  const vlanNum = Number(vlan)
  const vlanOk = vlanNum >= 1 && vlanNum <= 4094
  const gemOk = gem !== '' && Number(gem) <= 1023
  const unknownVlan = vlanOk && vlans.length > 0 && !vlans.some((v) => Number(v.vlan_id) === vlanNum)
  const used = vlanOk ? mostUsedGem(ports, vlanNum, untagged) : null
  const shown = vlans.filter((v) => String(v.vlan_id).includes(filter))

  const setVlan = (v: string) => onChange({ vlan: v, gem: gemFor(olt, ports, v, untagged) })
  const close = () => {
    setOpen(false)
    setFilter('')
  }

  return (
    <div className="grid grid-cols-2 gap-3 items-start">
      <div>
        <Field label="Service VLAN ID">
          <div className="relative">
            <input
              value={vlan}
              inputMode="numeric"
              autoComplete="off"
              onFocus={(e) => {
                e.target.select()
                setOpen(true)
              }}
              onClick={() => setOpen(true)}
              onBlur={close}
              onKeyDown={(e) => {
                if (e.key === 'Escape' || e.key === 'Enter') close()
              }}
              onChange={(e) => {
                const v = digits(e.target.value)
                setFilter(v)
                setOpen(true)
                setVlan(v)
              }}
              className={`${inputCls} pr-9 font-semibold`}
              placeholder="1-4094"
            />
            <ChevronDown className="pointer-events-none absolute right-3 top-2.5 h-4 w-4 text-slate-400" />
            {open && shown.length > 0 && (
              <ul className="absolute z-20 mt-1 max-h-56 w-full overflow-y-auto rounded-xl border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-900 py-1 text-sm shadow-lg">
                {shown.map((v) => (
                  <li key={v.vlan_id}>
                    <button
                      type="button"
                      tabIndex={-1}
                      // mousedown would blur the input and close the list before the click lands
                      onMouseDown={(e) => e.preventDefault()}
                      onClick={(e) => {
                        e.preventDefault()
                        e.stopPropagation()
                        setVlan(String(v.vlan_id))
                        close()
                      }}
                      className={`flex w-full items-center justify-between gap-2 px-3 py-1.5 text-left hover:bg-slate-100 dark:hover:bg-slate-800 ${
                        Number(v.vlan_id) === vlanNum ? 'font-bold text-primary' : 'text-slate-700 dark:text-slate-200'
                      }`}
                    >
                      <span>{v.vlan_id}</span>
                      <span className="text-[11px] font-normal text-slate-400">{v.serv_ports ?? 0} services</span>
                    </button>
                  </li>
                ))}
              </ul>
            )}
          </div>
        </Field>
        {!vlanOk ? (
          <span className="text-[11px] text-red-600 dark:text-red-400 mt-0.5 block">Enter a VLAN between 1 and 4094.</span>
        ) : unknownVlan ? (
          <span className="text-[11px] text-amber-600 dark:text-amber-400 mt-0.5 block">
            VLAN {vlanNum} was not on this OLT at the last sync. The pre-checks will verify it live.
          </span>
        ) : (
          <span className="text-[11px] text-muted-foreground mt-0.5 block">Pick from the OLT's VLANs or type one.</span>
        )}
      </div>

      <div>
        <Field label="GEM Port Index">
          <input
            value={gem}
            inputMode="numeric"
            autoComplete="off"
            onChange={(e) => onChange({ gem: digits(e.target.value) })}
            className={`${inputCls} font-semibold`}
            placeholder="0-1023"
          />
        </Field>
        {!gemOk ? (
          <span className="text-[11px] text-red-600 dark:text-red-400 mt-0.5 block">Enter a GEM port between 0 and 1023.</span>
        ) : used && used.gem !== Number(gem) ? (
          <button
            type="button"
            className="text-[11px] text-amber-600 dark:text-amber-400 mt-0.5 block text-left underline"
            onClick={() => onChange({ gem: String(used.gem) })}
          >
            VLAN {vlanNum} mostly uses GEM {used.gem} ({used.count} services). Use {used.gem}
          </button>
        ) : (
          <span className="text-[11px] text-muted-foreground mt-0.5 block">
            {used
              ? `Most used for VLAN ${vlanNum} (${used.count} services)`
              : `No ${untagged ? 'untagged' : 'tagged'} service uses this VLAN yet; check the GEM.`}
          </span>
        )}
      </div>
    </div>
  )
}
