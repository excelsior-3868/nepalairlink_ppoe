import { useState } from 'react'
import { Download, ChevronDown } from 'lucide-react'
import type { ExportFormat } from '../lib/exporter'

/** "Export ▾" button offering CSV or Excel. `onExport` may be async (shows "Exporting…"). */
export default function ExportMenu({ onExport, disabled }: { onExport: (format: ExportFormat) => void | Promise<void>; disabled?: boolean }) {
  const [open, setOpen] = useState(false)
  const [busy, setBusy] = useState(false)

  const run = async (f: ExportFormat) => {
    setOpen(false)
    setBusy(true)
    try { await onExport(f) } finally { setBusy(false) }
  }

  return (
    <div className="relative">
      <button
        type="button"
        disabled={disabled || busy}
        onClick={() => setOpen((o) => !o)}
        className="flex items-center gap-1.5 px-3.5 py-2 rounded-xl text-xs font-extrabold bg-[#002d5d] text-white hover:opacity-90 disabled:opacity-50 cursor-pointer"
      >
        <Download size={13} /> {busy ? 'Exporting…' : 'Export'} <ChevronDown size={12} />
      </button>
      {open && (
        <>
          <div className="fixed inset-0 z-10" onClick={() => setOpen(false)} />
          <div className="absolute right-0 mt-1.5 z-20 w-40 bg-white border border-slate-200 rounded-2xl shadow-xl p-1.5 text-xs font-bold text-slate-700">
            <button type="button" onClick={() => run('csv')} className="w-full text-left px-3 py-2 rounded-xl hover:bg-slate-50 cursor-pointer">CSV (.csv)</button>
            <button type="button" onClick={() => run('xlsx')} className="w-full text-left px-3 py-2 rounded-xl hover:bg-slate-50 cursor-pointer">Excel (.xlsx)</button>
          </div>
        </>
      )}
    </div>
  )
}
