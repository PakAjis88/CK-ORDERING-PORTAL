// Parses an outlet's WhatsApp "BALANCE STOCK dan TARIKH EXPIRED" message into stock-report rows.
// Pure functions only (no React, no network) so it can be tested with `npm test`.
//
// It never submits anything: the caller shows the result for review and only then fills the form.
// Everything lands in Batch 1 / Batch 2 of the existing form. Nothing here is saved anywhere.

const CARTON_WORD = /^(ctn|ctns|carton|cartons|kotak)$/i
const ZERO_WORD = /\b(habis|tiada|tidak\s*ada|nil)\b/i

// Words that carry no meaning when matching a message item to a catalogue product.
const NOISE = new Set([
  'serbuk', 'nut', 'nuts', 'funfruits', 'funfruit', 'carton', 'roasted', 'v2', 'dipping', 'sauce',
  'mbg', 'ck', 'balance', 'kosong', 'gallon', 'galon', 'the',
])
// Spelling differences between the WhatsApp template and the catalogue.
const SYNONYM = { ori: 'original', chilli: 'spicy', chili: 'spicy', cili: 'spicy' }
const SIZE_RE = /(\d+)\s*(gm|gn|g|kg|ml|l)\b/gi

const tokens = (s) =>
  String(s).toLowerCase()
    .replace(SIZE_RE, ' $1 ') // 490gm / 250gn / 10L -> bare number
    .replace(/[^a-z0-9]+/g, ' ').trim().split(/\s+/).filter(Boolean)
    .map((w) => SYNONYM[w] || w)
    .filter((w) => !NOISE.has(w))

const isNum = (w) => /^\d+$/.test(w)
const firstSize = (s) => (String(s).match(/\d+\s*(?:gm|gn|g|kg|ml|l)\b/i) || [''])[0].replace(/\s+/g, '')
const alnum = (s) => String(s).toLowerCase().replace(/[^a-z0-9]/g, '')

// Best catalogue match for a message item name, among the products of the right category.
// Words count 1, sizes 0.5 (outlets sometimes get the size wrong, e.g. "Tong 24L" vs 20L).
function bestProduct(name, candidates) {
  const mt = tokens(name)
  if (mt.length === 0) return { reason: 'noMatch' }
  const scored = candidates.map((p) => {
    const pt = new Set(tokens(p.name))
    let got = 0
    let total = 0
    mt.forEach((w) => { const wt = isNum(w) ? 0.5 : 1; total += wt; if (pt.has(w)) got += wt })
    return { p, score: total ? got / total : 0 }
  }).sort((a, b) => b.score - a.score)
  const top = scored[0]
  if (!top || top.score < 0.75) return { reason: 'noMatch' }
  if (scored[1] && top.score - scored[1].score < 0.05) return { reason: 'ambiguous' }
  return { product: top.p }
}

function toIso(d, m, y, raw, maxYear) {
  const day = Number(d), month = Number(m)
  const year = String(y).length === 2 ? 2000 + Number(y) : Number(y)
  const ok = month >= 1 && month <= 12 && day >= 1 && year >= 2000 && year <= maxYear
    && day <= new Date(Date.UTC(year, month, 0)).getUTCDate()
  return { raw, iso: ok ? `${year}-${String(month).padStart(2, '0')}-${String(day).padStart(2, '0')}` : null }
}

// Dates are DAY first (dd/mm/yy), as the supervisors write them: 25/1/27, 24.10.27, 10-9-2027.
// The same separator must be used twice, and a candidate may not run straight into more date-like
// digits ("5/10/09/27"). That keeps a quantity written in front of the date ("66 / 24/10/27",
// "27/ 30.07.27") from being swallowed as part of the date.
const DATE_RE = /(\d{1,2})\s*([/.-])\s*(\d{1,2})\s*\2\s*(\d{4}|\d{2})(?!\d)(?![/.-]\d)/y

function extractDates(raw, maxYear) {
  const found = []
  let firstBad = null // date-shaped but not a real date, e.g. the typo year in 10/9/37
  for (let i = 0; i < raw.length; i++) {
    if (!/\d/.test(raw[i]) || (i > 0 && /\d/.test(raw[i - 1]))) continue
    DATE_RE.lastIndex = i
    const m = DATE_RE.exec(raw)
    if (!m) continue
    const d = toIso(m[1], m[3], m[4], m[0].trim(), maxYear)
    const span = [i, i + m[0].length]
    if (d.iso) { found.push({ d, span }); i = span[1] - 1 } else if (!firstBad) firstBad = { d, span }
  }
  const used = found.length ? found : (firstBad ? [firstBad] : [])
  let rest = raw
  ;[...used].reverse().forEach(({ span }) => { rest = `${rest.slice(0, span[0])} ${rest.slice(span[1])}` })
  return { rest, dates: used.map((u) => u.d) }
}

// One batch string, e.g. "BALANCE STOCK/TARIKH EXPIRED (25/1/27) 10ctn" or "2ctn/030927" or "(habis)".
function parseBatch(raw, maxYear) {
  const ex = extractDates(` ${raw} `, maxYear)
  const dates = ex.dates
  let s = ex.rest
  // ddmmyy written without separators, e.g. 030927
  s = s.replace(/(?<!\d)(\d{2})(\d{2})(\d{2})(?!\d)/g, (m, d, mo, y) => { dates.push(toIso(d, mo, y, m, maxYear)); return ' ' })
  s = s.replace(/balance\s*stock|tarikh\s*expired?|\bbalance\b|\bstock\b|\bexpired?\b/gi, ' ')
  const num = s.match(/(\d+)\s*([a-z]+)?/i)
  // A lone dash ("-", "- / -") is how outlets write "none": read as 0 and flagged.
  const dash = !num && !ZERO_WORD.test(s) && /-/.test(s) && !/[a-z0-9]/i.test(s)
  const qty = num ? Number(num[1]) : (ZERO_WORD.test(s) || dash ? 0 : null)
  const word = num && num[2] ? num[2] : ''
  const unit = !num ? 'none' : !word ? 'bare' : CARTON_WORD.test(word) ? 'carton' : 'unit'
  // Anything with a real number left over after the first quantity (e.g. the "& 1/5" in "1 & 1/5") is
  // not understood; keep the first quantity but say so, instead of silently dropping it.
  let extra = ''
  if (num) {
    extra = `${s.slice(0, num.index)} ${s.slice(num.index + num[0].length)}`
      .replace(/^[\s:/()-]+|[\s:/()-]+$/g, '').replace(/\s+/g, ' ')
    if (!/[1-9]/.test(extra)) extra = ''
  }
  return { qty, unit, word, dates, dash, extra, hasData: qty !== null || dates.length > 0 }
}

/**
 * @param {string} text      the pasted WhatsApp message
 * @param {Array}  products  live catalogue: { id, name, category (1 dry / 2 Funfruits), units_per_carton }
 * @param {{today?: string, maxYear?: number}} opts  today = 'yyyy-mm-dd' (for "already expired" warnings)
 */
export function parseStockMessage(text, products, { today = '', maxYear = 2030 } = {}) {
  // ---- 1. split the message into items ---------------------------------------------------------
  let outletName = null
  let section = 'dry' // dry | fun | ignore (the "Tong Kosong" block is not part of the report)
  let cur = null
  const items = []
  String(text || '').replace(/\r/g, '').split('\n').forEach((rawLine) => {
    const line = rawLine.trim()
    if (!line) return
    const outlet = !items.length && !outletName && line.match(/^outlet\s+(.+)$/i)
    if (outlet) { outletName = outlet[1].trim(); return }
    // "1. Name", "1.Name" and the doubled "2.2. Name" some supervisors type
    const item = line.match(/^(\d+)\s*[.)](?:\s*\d+\s*[.)])*\s*(.+)$/)
    if (item) {
      const colon = item[2].indexOf(':')
      const name = (colon < 0 ? item[2] : item[2].slice(0, colon)).trim()
      const rest = colon < 0 ? '' : item[2].slice(colon + 1)
      const sec = section === 'ignore' || /kosong/i.test(name) ? 'ignore'
        : /funfruit|gallon|galon/i.test(name) ? 'fun' : section
      cur = { name, rest, extra: [], section: sec }
      items.push(cur)
      return
    }
    if (/tong\s*kosong/i.test(line)) { section = 'ignore'; cur = null; return }
    if (/isi balance stock sahaja|bahagian bawah/i.test(line)) { section = 'fun'; cur = null; return }
    if (line.startsWith('*')) { cur = null; return } // title line
    if (!cur) return
    const bullet = line.match(/^[-–—•·]\s*(.*)$/)
    if (bullet) cur.extra.push(bullet[1])
    else if (/^[\d(]/.test(line)) cur.extra.push(line) // a value on the next line, with no dash
    // anything else (e.g. "Sila hantar sebelum Jam 4 ptg") is chatter and is ignored
  })

  // ---- 2. match each item to a product and read its batches --------------------------------------
  const ignored = []
  const unmatched = []
  const noData = []
  const warnings = []
  const staged = []
  const seen = new Set()
  items.forEach((it) => {
    if (it.section === 'ignore') { ignored.push(it.name); return }
    const pool = products.filter((p) => p.category === (it.section === 'fun' ? 2 : 1))
    const hit = bestProduct(it.name, pool)
    const rawValue = [it.rest, ...it.extra].join(' ').replace(/\s+/g, ' ').trim()
    if (!hit.product) { unmatched.push({ name: it.name, raw: rawValue, reason: hit.reason }); return }
    if (seen.has(hit.product.id)) { warnings.push({ kind: 'dupe', name: it.name, product: hit.product.name }); return }
    seen.add(hit.product.id)
    const batches = [it.rest, ...it.extra].map((b) => parseBatch(b, maxYear)).filter((b) => b.hasData)
    if (batches.length === 0) { noData.push({ name: it.name, product: hit.product }); return }
    staged.push({ it, product: hit.product, batches })
  })

  // Does this outlet write cartons in the dry-goods block? Decides what a bare number means there:
  // "Central i-City" writes 150 / 59 (units); "Empire Subang" writes 2ctn and also a bare "2" (cartons).
  const bareMode = staged.some((s) => s.it.section === 'dry' && s.batches.some((b) => b.unit === 'carton')) ? 'carton' : 'unit'

  // ---- 3. convert to units / ISO dates and collect warnings ----------------------------------------
  const entries = staged.map(({ it, product, batches }) => {
    const warn = []
    const upc = Number(product.units_per_carton) || 1
    let list = batches.map((b) => {
      let units
      let qtyText = `${b.qty}${b.word ? ` ${b.word}` : ''}`
      if (b.qty === null) { warn.push({ kind: 'noQty' }); return null }
      if (b.unit === 'carton') units = b.qty * upc
      else if (b.unit === 'unit') units = b.qty
      else if (b.qty === 0) units = 0
      else if (it.section === 'fun') {
        units = b.qty * upc // the template says "(Carton)" for Funfruits
        if (upc > 1) warn.push({ kind: 'assumedCartons', qty: b.qty })
      } else if (bareMode === 'carton') {
        units = b.qty * upc
        warn.push({ kind: 'assumedCartons', qty: b.qty })
      } else {
        units = b.qty
        warn.push({ kind: 'assumedUnits', qty: b.qty })
      }
      if (b.unit === 'none') qtyText = b.dash ? '-' : ''
      if (b.dash) warn.push({ kind: 'dashZero' })
      if (b.extra) warn.push({ kind: 'extraText', raw: b.extra, qty: b.qty })
      let expiry = ''
      let badDate = false
      if (b.dates.length > 1) warn.push({ kind: 'multiDates' })
      if (b.dates[0]) {
        if (b.dates[0].iso && units > 0) expiry = b.dates[0].iso
        else if (!b.dates[0].iso) { badDate = true; warn.push({ kind: 'badDate', raw: b.dates[0].raw, maxYear }) }
        else warn.push({ kind: 'zeroExpiry', raw: b.dates[0].raw })
      }
      if (expiry && today && expiry < today) warn.push({ kind: 'pastDate', raw: b.dates[0].raw })
      return { units, qtyText, expiry, badDate }
    }).filter(Boolean)
    if (list.length === 0) return null
    if (list.length > 2) { warn.push({ kind: 'extraBatches', count: list.length - 2 }); list = list.slice(0, 2) }
    // Batch 1 is the "nearest expiry" batch.
    if (list.length === 2 && list[0].expiry && list[1].expiry && list[0].expiry > list[1].expiry) {
      list = [list[1], list[0]]
      warn.push({ kind: 'reordered' })
    }
    if (list[0].units > 0 && !list[0].expiry && !list[0].badDate) {
      warn.push({ kind: product.category === 1 ? 'noExpiryDry' : 'noExpiryFun' })
    }
    const asked = firstSize(it.name)
    const have = firstSize(product.name)
    const askedNum = asked.match(/\d+/)
    const haveNum = have.match(/\d+/)
    if (askedNum && haveNum && askedNum[0] !== haveNum[0]) warn.push({ kind: 'sizeMismatch', asked, have })
    return { product, sourceName: it.name, batches: list, warnings: warn }
  }).filter(Boolean)

  const filled = new Set(entries.map((e) => e.product.id))
  const missing = products.filter((p) => !filled.has(p.id))
  return { outletName, bareMode, entries, unmatched, ignored, noData, missing, warnings }
}

// Entries -> the { [productId]: { qty, expiry, qty2, expiry2 } } shape the stock form uses.
export const toRows = (entries) => Object.fromEntries(entries.map((e) => {
  const [a, b] = e.batches
  return [e.product.id, {
    qty: String(a.units), expiry: a.expiry || '',
    qty2: b ? String(b.units) : '', expiry2: b?.expiry || '',
  }]
}))

// null = the message has no "Outlet ..." line or we don't know which outlet the form is for.
export function outletMatches(parsedName, expectedName) {
  if (!parsedName || !expectedName) return null
  const a = alnum(parsedName)
  const b = alnum(expectedName)
  return !!a && !!b && (a === b || a.includes(b) || b.includes(a))
}
