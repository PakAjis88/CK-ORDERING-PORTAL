import { useMemo, useState } from 'react'
import { useT } from '../lib/i18n'
import { fmtDate, todayISO } from '../lib/format'
import { parseStockMessage, toRows, outletMatches } from '../lib/stockPaste'
import { MAX_YEAR } from './ExpiryDateInput'

// Paste an outlet's WhatsApp stock message -> review what was understood -> fill the form.
// This only fills the form's fields. The report is still checked and submitted with the normal Submit button.

const WARN_KEY = {
  badDate: 'pwBadDate', pastDate: 'pwPastDate', sizeMismatch: 'pwSize', assumedCartons: 'pwAssumedCartons',
  assumedUnits: 'pwAssumedUnits', noExpiryFun: 'pwNoExpiryFun', noExpiryDry: 'pwNoExpiryDry', reordered: 'pwReordered',
  extraBatches: 'pwExtra', dupe: 'pwDupe', zeroExpiry: 'pwZeroExpiry', multiDates: 'pwMulti', noQty: 'pwNoQty',
  dashZero: 'pwDashZero', extraText: 'pwExtraText',
}
// Problems the user must fix before the form will submit; everything else is only a heads-up.
const MUST_FIX = new Set(['badDate', 'noExpiryDry', 'noQty'])

const hasValue = (r) => !!r && !!(r.qty || r.expiry || r.qty2 || r.expiry2)

export default function PasteStockModal({ products, rows, outletName, onApply, onClose }) {
  const { t } = useT()
  const [text, setText] = useState('')
  const [result, setResult] = useState(null)

  const patch = useMemo(() => (result ? toRows(result.entries) : {}), [result])
  const count = result ? result.entries.length : 0
  const replacing = Object.keys(patch).some((id) => hasValue(rows[id]))
  const nameOk = result ? outletMatches(result.outletName, outletName) : null

  const check = () => setResult(parseStockMessage(text, products, { today: todayISO(), maxYear: MAX_YEAR }))
  const warnText = (w) => t(WARN_KEY[w.kind], w)

  return (
    <div className="fixed inset-0 z-[60] flex items-center justify-center p-4 bg-slate-900/50">
      <div className="bg-white rounded-2xl shadow-xl max-w-4xl w-full max-h-[90vh] flex flex-col">
        <div className="flex items-center justify-between px-5 py-4 border-b border-slate-100">
          <h3 className="font-semibold">{t('pasteTitle')}</h3>
          <button onClick={onClose} className="text-sm text-slate-500 hover:text-slate-800 border border-slate-300 hover:bg-slate-50 px-3 py-1.5 rounded-lg font-medium">{t('cancel')}</button>
        </div>

        <div className="p-5 overflow-y-auto space-y-4">
          {!result && (
            <>
              <p className="text-sm text-slate-600">{t('pasteHint')}</p>
              <textarea
                value={text} onChange={(e) => setText(e.target.value)} rows={14} autoFocus
                placeholder={t('pastePlaceholder')}
                className="w-full border border-slate-300 rounded-lg p-3 text-xs font-mono"
              />
              <div>
                <button
                  onClick={check} disabled={!text.trim()}
                  className="bg-teal-600 hover:bg-teal-700 disabled:bg-slate-300 text-white text-sm font-medium px-5 py-2.5 rounded-lg transition"
                >
                  {t('pasteCheck')}
                </button>
              </div>
            </>
          )}

          {result && (
            <>
              {nameOk === false && (
                <div className="text-sm rounded-lg border border-red-300 bg-red-50 text-red-700 px-4 py-3">
                  {t('pasteOutletBad', { said: result.outletName, expected: outletName })}
                </div>
              )}
              {result.warnings.map((w, i) => (
                <div key={i} className="text-xs rounded-lg border border-amber-200 bg-amber-50 text-amber-800 px-3 py-2">{warnText(w)}</div>
              ))}

              {count === 0 ? (
                <div className="text-sm rounded-lg border border-amber-200 bg-amber-50 text-amber-800 px-4 py-3">{t('pasteNothing')}</div>
              ) : (
                <div className="border border-slate-200 rounded-xl overflow-x-auto">
                  <table className="w-full text-sm min-w-[680px]">
                    <thead className="bg-slate-50 text-slate-500 text-xs">
                      <tr>
                        <th className="text-left font-medium px-3 py-2">{t('pasteColLine')}</th>
                        <th className="text-left font-medium px-3 py-2">{t('pasteColProduct')}</th>
                        <th className="text-left font-medium px-3 py-2">{t('pasteColB1')}</th>
                        <th className="text-left font-medium px-3 py-2">{t('pasteColB2')}</th>
                        <th className="text-left font-medium px-3 py-2">{t('pasteColNotes')}</th>
                      </tr>
                    </thead>
                    <tbody>
                      {result.entries.map((e) => (
                        <tr key={e.product.id} className="border-t border-slate-100 align-top">
                          <td className="px-3 py-2 text-xs text-slate-500">
                            <div>{e.sourceName}</div>
                            <div className="font-mono">{e.batches.map((b) => b.qtyText).filter(Boolean).join(' + ')}</div>
                          </td>
                          <td className="px-3 py-2 font-medium leading-tight">{e.product.name}</td>
                          {[0, 1].map((i) => {
                            const b = e.batches[i]
                            return (
                              <td key={i} className="px-3 py-2 whitespace-nowrap">
                                {b ? (
                                  <>
                                    <span className="font-mono">{b.units}</span>{' '}
                                    <span className="text-xs text-slate-500">{b.expiry ? fmtDate(b.expiry) : '—'}</span>
                                  </>
                                ) : <span className="text-slate-300">—</span>}
                              </td>
                            )
                          })}
                          <td className="px-3 py-2 text-xs space-y-1">
                            {e.warnings.length === 0 && <span className="text-emerald-600">✓</span>}
                            {e.warnings.map((w, i) => (
                              <div key={i} className={MUST_FIX.has(w.kind) ? 'text-red-600' : 'text-amber-700'}>{warnText(w)}</div>
                            ))}
                          </td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              )}

              {result.unmatched.length > 0 && (
                <div>
                  <div className="text-xs font-semibold text-slate-500 uppercase tracking-wide mb-1">{t('pasteUnmatched')}</div>
                  <ul className="text-sm text-slate-600 space-y-0.5">
                    {result.unmatched.map((u, i) => (
                      <li key={i}>{u.name} <span className="text-xs text-slate-400">({u.raw || '—'}) · {t(u.reason === 'ambiguous' ? 'pasteReasonAmbiguous' : 'pasteReasonNoMatch')}</span></li>
                    ))}
                  </ul>
                </div>
              )}
              {result.noData.length > 0 && (
                <div>
                  <div className="text-xs font-semibold text-slate-500 uppercase tracking-wide mb-1">{t('pasteNoData')}</div>
                  <ul className="text-sm text-slate-600 space-y-0.5">{result.noData.map((n, i) => <li key={i}>{n.product.name}</li>)}</ul>
                </div>
              )}
              {count > 0 && result.missing.filter((p) => !result.noData.some((n) => n.product.id === p.id)).length > 0 && (
                <div>
                  <div className="text-xs font-semibold text-slate-500 uppercase tracking-wide mb-1">{t('pasteMissing')}</div>
                  <ul className="text-sm text-slate-600 space-y-0.5">
                    {result.missing.filter((p) => !result.noData.some((n) => n.product.id === p.id)).map((p) => <li key={p.id}>{p.name}</li>)}
                  </ul>
                </div>
              )}
              {result.ignored.length > 0 && (
                <div className="text-xs text-slate-400">{t('pasteIgnored', { list: result.ignored.join(', ') })}</div>
              )}
            </>
          )}
        </div>

        {result && (
          <div className="px-5 py-4 border-t border-slate-100">
            {replacing && <div className="text-xs text-amber-700 mb-2">{t('pasteReplaceNote')}</div>}
            <div className="flex flex-wrap gap-2">
              <button onClick={() => setResult(null)} className="border border-slate-300 hover:bg-slate-50 text-slate-700 text-sm font-medium px-4 py-2.5 rounded-lg">{t('pasteEdit')}</button>
              <button
                onClick={() => onApply(patch)} disabled={count === 0}
                className="ml-auto bg-teal-600 hover:bg-teal-700 disabled:bg-slate-300 text-white text-sm font-medium px-5 py-2.5 rounded-lg transition"
              >
                {t(replacing ? 'pasteReplace' : 'pasteFill', { n: count })}
              </button>
            </div>
          </div>
        )}
      </div>
    </div>
  )
}
