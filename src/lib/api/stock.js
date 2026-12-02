import { supabase } from '../supabaseClient'

export async function isStockWindowOpen() {
  const { data, error } = await supabase.rpc('is_stock_window_open')
  if (error) throw error
  return data
}

// The month being reported right now, e.g. '2026-11' on 2 Dec 2026 (the window stays open until the
// end of the 4th for the previous month), otherwise this month. Decided by the database.
export async function getStockReportMonth() {
  const { data, error } = await supabase.rpc('stock_report_month')
  if (error) throw error
  return data
}

export async function setStockWindowOverride(enabled) {
  const { error } = await supabase.rpc('set_stock_window_override', { p_enabled: enabled })
  if (error) throw error
}

// Operator-only: clear an outlet's report for a month so they can submit again.
export async function reopenStockReport(outletId, month) {
  const { error } = await supabase.rpc('reopen_stock_report', { p_outlet_id: outletId, p_month: month })
  if (error) throw error
}

export async function getMyStockReport(month) {
  const { data, error } = await supabase
    .from('stock_reports')
    .select('id, outlet_id, report_month, submitted_at, lines:stock_report_lines(product_id, qty_on_hand, nearest_expiry, qty_on_hand_2, nearest_expiry_2)')
    .eq('report_month', month)
    .maybeSingle()
  if (error) throw error
  return data
}

// lines: [{ productId, qtyOnHand, nearestExpiry, qtyOnHand2, nearestExpiry2 }]
export async function submitStockReport(lines) {
  const { error } = await supabase.rpc('submit_stock_report', {
    p_lines: lines.map((l) => ({
      product_id: l.productId,
      qty_on_hand: l.qtyOnHand,
      nearest_expiry: l.nearestExpiry || null,
      qty_on_hand_2: l.qtyOnHand2 ?? null,
      nearest_expiry_2: l.nearestExpiry2 || null,
    })),
  })
  if (error) throw error
}

// Operator-only: submit a stock report on an outlet's behalf, bypassing the reporting window.
export async function submitStockReportForOutlet(outletId, month, lines) {
  const { error } = await supabase.rpc('submit_stock_report_for_outlet', {
    p_outlet_id: outletId,
    p_month: month,
    p_lines: lines.map((l) => ({
      product_id: l.productId,
      qty_on_hand: l.qtyOnHand,
      nearest_expiry: l.nearestExpiry || null,
      qty_on_hand_2: l.qtyOnHand2 ?? null,
      nearest_expiry_2: l.nearestExpiry2 || null,
    })),
  })
  if (error) throw error
}

// Operator: all reports for a given month, across outlets.
export async function listStockReports(month) {
  const { data, error } = await supabase
    .from('stock_reports')
    .select(`
      id, outlet_id, report_month, submitted_at,
      outlet:outlets(id, code, name),
      lines:stock_report_lines(product_id, qty_on_hand, nearest_expiry, qty_on_hand_2, nearest_expiry_2, product:products(id, code, name))
    `)
    .eq('report_month', month)
    .order('submitted_at', { ascending: false })
  if (error) throw error
  return data
}
