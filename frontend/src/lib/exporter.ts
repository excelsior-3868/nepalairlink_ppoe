import { buildXlsx } from './xlsx'

export type ExportFormat = 'csv' | 'xlsx'

export interface ReportSpec {
  title: string
  subtitle?: string
  head: string[]
  rows: (string | number | null | undefined)[][]
  /** header names to format as money in Excel */
  moneyHeads?: string[]
  /** file name without extension */
  filename: string
}

/** Downloads a titled report as CSV or a real .xlsx. */
export function downloadReport(format: ExportFormat, spec: ReportSpec): void {
  let blob: Blob
  if (format === 'csv') {
    const esc = (v: any) => `"${String(v ?? '').replace(/"/g, '""')}"`
    const lines: any[][] = [[spec.title]]
    if (spec.subtitle) lines.push([spec.subtitle])
    lines.push([], spec.head, ...spec.rows)
    blob = new Blob(['﻿' + lines.map((l) => l.map(esc).join(',')).join('\n')], { type: 'text/csv;charset=utf-8;' })
  } else {
    const moneyCols = (spec.moneyHeads || []).map((h) => spec.head.indexOf(h)).filter((i) => i >= 0)
    blob = buildXlsx({
      sheetName: spec.title.replace(/[\\/?*[\]:]/g, ''),
      title: spec.title, subtitle: spec.subtitle, head: spec.head, rows: spec.rows, moneyCols,
    })
  }
  const a = document.createElement('a')
  a.href = URL.createObjectURL(blob)
  a.download = `${spec.filename}.${format}`
  a.click()
  URL.revokeObjectURL(a.href)
}

/** Fetches every page of a paginated endpoint (for exports). `pick` returns the paginator from a response body. */
export async function fetchAllPages(
  get: (page: number) => Promise<any>,
  pick: (body: any) => { data: any[]; last_page: number },
  maxPages = 200,
): Promise<any[]> {
  const out: any[] = []
  for (let page = 1; page <= maxPages; page++) {
    const p = pick(await get(page))
    out.push(...(p.data || []))
    if (page >= (p.last_page || 1)) break
  }
  return out
}

export const periodText = (from?: string, to?: string) =>
  from || to ? `Period: ${from || 'start'} to ${to || 'today'}` : 'Period: All time'
