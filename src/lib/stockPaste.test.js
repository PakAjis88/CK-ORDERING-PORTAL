// Run with: npm test   (uses Node's built-in test runner; no extra dependencies)
import test from 'node:test'
import assert from 'node:assert/strict'
import { parseStockMessage, toRows, outletMatches } from './stockPaste.js'

// Live catalogue names (they differ from supabase/seed_catalogue.sql; the portal Catalogue tab is the source of truth).
const P = (id, name, category, units_per_carton) => ({ id, name, category, units_per_carton })
const products = [
  P('kuah', 'Kuah Rojak (original) 490g', 1, 12),
  P('ori', 'Serbuk Asam Boi Ori V2 150G', 1, 20),
  P('pedas', 'Serbuk Asam Boi Pedas V2 120G', 1, 20),
  P('cashew', 'Nuttybites Roasted Cashew 30G', 1, 30),
  P('almond', 'Nuttybites Roasted Almond 30G', 1, 30),
  P('pistachio', 'Nuttybites Roasted Pistachio 30G', 1, 30),
  P('mix', 'Nuttybites Roasted Mix 40G', 1, 30),
  P('sos', 'Sos Asam Boi Dipping Sauce 250gm', 1, 15),
  P('f-ori', 'Serbuk Asam boi (Original) 1Kg', 2, 4),
  P('f-pedas', 'Asam Boi Pedas 1Kg', 2, 4),
  P('f-sweet', 'Ck Sweet Spicy 1kg', 2, 4),
  P('f-kuah', 'MBG CK Kuah Rojak 10L', 2, 1),
  P('f-tong', 'Sos Asam Boi Tong 20L', 2, 1),
]
const run = (text) => parseStockMessage(text, products, { today: '2026-12-02' })
const rows = (text) => toRows(run(text).entries)
const row = (qty, expiry = '', qty2 = '', expiry2 = '') => ({ qty: String(qty), expiry, qty2: String(qty2), expiry2 })

const NU_SENTRAL = `Outlet Nu Sentral

*BALANCE STOCK dan TARIKH EXPIRED*
1. Kuah Rojak 490gm : BALANCE STOCK/TARIKH EXPIRED (25/1/27) 10ctn
2. Serbuk Asam Boi Ori 150gm : BALANCE STOCK/TARIKH EXPIRED (01/9/27) (habis)
3. Serbuk Asam Boi Pedas 120gm : BALANCE STOCK/TARIKH EXPIRED (14/9/27) 7ctn
4. Nuttybites Roasted Cashew Nut : BALANCE STOCK/TARIKH EXPIRED (habis)
5. Nuttybites Almond Nut: BALANCE STOCK/TARIKH EXPIRED (14/3/27) 6ctn
6. Nuttybites Pistachio Nut: BALANCE STOCK/TARIKH EXPIRED (30/7/27) 6ctn
7. Nuttybites Mix Nut: BALANCE STOCK/TARIKH EXPIRED (14/3/27) 8ctn
8. Sos Asam Boi 250gm: BALANCE STOCK/TARIKH EXPIRED (10/9/27) 7ctn
9. Dried Red Dragon 50gm: BALANCE STOCK/TARIKH EXPIRED (habis)

*Bahagian bawah ni Isi Balance Stock Sahaja:*
1. Serbuk Asam Boi Original Funfruits (Carton): Balance 5ctn
2. Serbuk Asam Boi Pedas Funfruits (Carton): Balance (habis)
3. Sweet Chilli Funfruits(Carton): Balance 6ctn
4. Kuah Rojak Gallon (Carton) : Balance (habis)
5. Sos Asam Boi Tong 24L (Carton): Balance (1tong)

*Tong Kosong*
6. Tong Asam Boi 20L Kosong : tidak ada
7. Tong Kuah Rojak Kosong: tidak ada

Sila hantar sebelum Jam 4 ptg ini . Tolong kira betul2 stock dan expired date nya. Terima kasih atas kerjasama kamu.`

const AEON_SHAH_ALAM = `Outlet Aeon Shah Alam
*BALANCE STOCK dan TARIKH EXPIRED*
1. Kuah Rojak 490gm : BALANCE STOCK/TARIKH EXPIRED
 -4ctn (27/3/27)
2. Serbuk Asam Boi Ori 150gm : BALANCE STOCK/TARIKH EXPIRED
 -2ctn(10/9/37)
3. Serbuk Asam Boi Pedas 120gm : BALANCE STOCK/TARIKH EXPIRED
 -4ctn(6/8/27)
4. Nuttybites Roasted Cashew Nut : BALANCE STOCK/TARIKH EXPIRED
 -3ctn (30/7/27)
5. Nuttybites Almond Nut: BALANCE STOCK/TARIKH EXPIRED
 -2ctn (30/5/27)
6. Nuttybites Pistachio Nut: BALANCE STOCK/TARIKH EXPIRED
 -5ctn (30/5/27)
7. Nuttybites Mix Nut: BALANCE STOCK/TARIKH EXPIRED
8. Sos Asam Boi 250gm: BALANCE STOCK/TARIKH EXPIRED
 -4ctn (10/9/27)
9. Dried Red Dragon 50gm: BALANCE STOCK/TARIKH EXPIRED :0
*Bahagian bawah ni Isi Balance Stock Sahaja:*
1. Serbuk Asam Boi Original Funfruits (Carton): Balance
-8ctn
-2ctn(8/9/27)
2. Serbuk Asam Boi Pedas Funfruits (Carton): Balance
-3ctn (7/3/27)
-2ctn (13/1/27)
3. Sweet Chilli Funfruits(Carton): Balance
 -2ctn (5/8/27)
4. Kuah Rojak Gallon (Carton) : Balance :2 gallon
5. Sos Asam Boi Tong 24L (Carton): Balance :1gallon
*Tong Kosong*
6. Tong Asam Boi 20L Kosong :2
7. Tong Kuah Rojak Kosong: 0`

const CENTRAL_ICITY = `Outlet Central I-city
*BALANCE STOCK dan TARIKH EXPIRED*
1. Kuah Rojak 490gm : BALANCE STOCK 0 /TARIKH EXPIRED 26/02/27
2. Serbuk Asam Boi Ori 150gm : BALANCE STOCK 150/TARIKH EXPIRED 06/08/27
3. Serbuk Asam Boi Pedas 120gm : BALANCE STOCK 155/TARIKH EXPIRED 22/04/27
4. Nuttybites Roasted Cashew Nut : BALANCE STOCK 59/TARIKH EXPIRED 30/07/27
5. Nuttybites Almond Nut: BALANCE STOCK 50/TARIKH EXPIRED 14/03/27
6. Nuttybites Pistachio Nut: BALANCE STOCK 60/TARIKH EXPIRED 30/07/27
7. Nuttybites Mix Nut: BALANCE STOCK 90/TARIKH EXPIRED 30/07/27
8. Sos Asam Boi 250gm: BALANCE STOCK 58/TARIKH EXPIRED 13/01/27
9. Dried Red Dragon 50gm: BALANCE STOCK 0/TARIKH EXPIRED 0
*Bahagian bawah ni Isi Balance Stock Sahaja:*
1. Serbuk Asam Boi Original Funfruits (Carton):2ctn
2. Serbuk Asam Boi Pedas Funfruits (Carton): 2ctn
3. Sweet Chilli Funfruits(Carton): 8pck
4. Kuah Rojak Gallon (Carton) :0
5. Sos Asam Boi Tong 24L (Carton):2 Tong
*Tong Kosong*
6. Tong Asam Boi 20L Kosong :
7. Tong Kuah Rojak Kosong: `

const EMPIRE_SUBANG = `Outlet Empire Subang
*BALANCE STOCK dan TARIKH EXPIRED*
1. Kuah Rojak 490gm : 2ctn/030927
2. Serbuk Asam Boi Ori 150gm : 5ctn/100927
3. Serbuk Asam Boi Pedas 120gm : 2ctn/200627
4. Nuttybites Roasted Cashew Nut : 4ctn/100827
5. Nuttybites Almond Nut: 2/300727
6. Nuttybites Pistachio Nut: 2/300727
7. Nuttybites Mix Nut: 4ctn/100827
8. Sos Asam Boi 250gm: 0
9. Dried Red Dragon 50gm: 0
*Bahagian bawah ni Isi Balance Stock Sahaja:*
1. Serbuk Asam Boi Original Funfruits (Carton): 0
2. Serbuk Asam Boi Pedas Funfruits (Carton):1ctn
3. Sweet Chilli Funfruits(Carton): 0
4. Kuah Rojak Gallon (Carton) : 1
5. Sos Asam Boi Tong 24L (Carton): 1
*Tong Kosong*
6. Tong Asam Boi 20L Kosong :1
7. Tong Kuah Rojak Kosong: 1`

const kinds = (text, id) => run(text).entries.find((e) => e.product.id === id).warnings.map((w) => w.kind)

test('NU Sentral: matches the 13 rows the user already verified in the portal', () => {
  assert.deepEqual(rows(NU_SENTRAL), {
    kuah: row(120, '2027-01-25'),
    ori: row(0),
    pedas: row(140, '2027-09-14'),
    cashew: row(0),
    almond: row(180, '2027-03-14'),
    pistachio: row(180, '2027-07-30'),
    mix: row(240, '2027-03-14'),
    sos: row(105, '2027-09-10'),
    'f-ori': row(20),
    'f-pedas': row(0),
    'f-sweet': row(24),
    'f-kuah': row(0),
    'f-tong': row(1),
  })
  const r = run(NU_SENTRAL)
  assert.equal(r.outletName, 'Nu Sentral')
  assert.deepEqual(r.unmatched.map((u) => u.name), ['Dried Red Dragon 50gm'])
  assert.equal(r.ignored.length, 2) // the two empty-tong lines
  assert.equal(r.missing.length, 0)
})

test('Aeon Shah Alam: dash lines, two batches, typo year, empty item', () => {
  const r = run(AEON_SHAH_ALAM)
  const got = toRows(r.entries)
  assert.deepEqual(got.kuah, row(48, '2027-03-27'))
  assert.deepEqual(got.ori, row(40, ''))            // 10/9/37 is not a valid year -> left blank, warned
  assert.deepEqual(got.pedas, row(80, '2027-08-06'))
  assert.deepEqual(got.cashew, row(90, '2027-07-30'))
  assert.deepEqual(got.sos, row(60, '2027-09-10'))
  assert.deepEqual(got['f-ori'], row(32, '', 8, '2027-09-08')) // 8ctn undated + 2ctn dated
  assert.deepEqual(got['f-pedas'], row(8, '2027-01-13', 12, '2027-03-07')) // nearest expiry goes first
  assert.deepEqual(got['f-sweet'], row(8, '2027-08-05'))
  assert.deepEqual(got['f-kuah'], row(2))           // "2 gallon"
  assert.deepEqual(got['f-tong'], row(1))           // "1gallon"
  assert.ok(kinds(AEON_SHAH_ALAM, 'ori').includes('badDate'))
  assert.ok(kinds(AEON_SHAH_ALAM, 'f-pedas').includes('reordered'))
  assert.ok(kinds(AEON_SHAH_ALAM, 'f-ori').includes('noExpiryFun')) // warning only
  assert.ok(kinds(AEON_SHAH_ALAM, 'f-tong').includes('sizeMismatch'))
  assert.deepEqual(r.noData.map((n) => n.product.id), ['mix'])      // the Mix line has no value
  assert.ok(r.missing.some((p) => p.id === 'mix'))
  assert.deepEqual(r.unmatched.map((u) => u.name), ['Dried Red Dragon 50gm'])
})

test('Central i-City: bare numbers are units, 8pck, expiry dropped on zero stock', () => {
  const r = run(CENTRAL_ICITY)
  const got = toRows(r.entries)
  assert.equal(r.bareMode, 'unit')
  assert.deepEqual(got.kuah, row(0))                // 0 stock: the old expiry is not carried over
  assert.deepEqual(got.ori, row(150, '2027-08-06'))
  assert.deepEqual(got.pedas, row(155, '2027-04-22'))
  assert.deepEqual(got.cashew, row(59, '2027-07-30'))
  assert.deepEqual(got.almond, row(50, '2027-03-14'))
  assert.deepEqual(got.pistachio, row(60, '2027-07-30'))
  assert.deepEqual(got.mix, row(90, '2027-07-30'))
  assert.deepEqual(got.sos, row(58, '2027-01-13'))
  assert.deepEqual(got['f-ori'], row(8))
  assert.deepEqual(got['f-pedas'], row(8))
  assert.deepEqual(got['f-sweet'], row(8))          // 8pck = 8 units
  assert.deepEqual(got['f-kuah'], row(0))
  assert.deepEqual(got['f-tong'], row(2))
  assert.ok(kinds(CENTRAL_ICITY, 'ori').includes('assumedUnits'))
  assert.equal(r.ignored.length, 2)
})

test('Empire Subang: ddmmyy dates, bare "2" is cartons because this outlet writes ctn', () => {
  const r = run(EMPIRE_SUBANG)
  const got = toRows(r.entries)
  assert.equal(r.bareMode, 'carton')
  assert.deepEqual(got.kuah, row(24, '2027-09-03'))
  assert.deepEqual(got.ori, row(100, '2027-09-10'))
  assert.deepEqual(got.pedas, row(40, '2027-06-20'))
  assert.deepEqual(got.cashew, row(120, '2027-08-10'))
  assert.deepEqual(got.almond, row(60, '2027-07-30'))     // "2/300727" -> 2 ctn
  assert.deepEqual(got.pistachio, row(60, '2027-07-30'))
  assert.deepEqual(got.mix, row(120, '2027-08-10'))
  assert.deepEqual(got.sos, row(0))
  assert.deepEqual(got['f-ori'], row(0))
  assert.deepEqual(got['f-pedas'], row(4))
  assert.deepEqual(got['f-sweet'], row(0))
  assert.deepEqual(got['f-kuah'], row(1))
  assert.deepEqual(got['f-tong'], row(1))
  assert.ok(kinds(EMPIRE_SUBANG, 'almond').includes('assumedCartons'))
})

const LRT_BANGSAR = `*BALANCE STOCK dan TARIKH EXPIRED*
1.Kuah Rojak 490gm : - / -
2.2. Serbuk Asam Boi Ori 150gm : 66 / 24.10.27
3. Serbuk Asam Boi Pedas 120gm : 65 / 22.04.27
4. Nuttybites Roasted Cashew Nut : 56 / 30.07.27
5. Nuttybites Almond Nut: 45 / 30.07.27
6. Nuttybites Pistachio Nut: 27/ 30.07.27
7. Nuttybites Mix Nut: 30 / 30.07.27
8. Sos Asam Boi 250gm:45 /13.01.27
9. Dried Red Dragon 50gm: - / -

*Bahagian bawah ni Isi Balance Stock Sahaja:*
1. Serbuk Asam Boi Original Funfruits (Carton): 4 CTN
2. Serbuk Asam Boi Pedas Funfruits (Carton): -
3. Sweet Chilli Funfruits(Carton): 4
4. Kuah Rojak Gallon (Carton) : 1 & 1/5
5. Sos Asam Boi Tong 24L (Carton):-

*Tong Kosong*
6. Tong Asam Boi 20L Kosong : -
7. Tong Kuah Rojak Kosong: -`

test('LRT Bangsar: dd.mm.yy dates, dashes, "2.2." numbering, qty before date, "1 & 1/5"', () => {
  const r = run(LRT_BANGSAR)
  const got = toRows(r.entries)
  assert.equal(r.bareMode, 'unit')
  assert.deepEqual(got.kuah, row(0))                    // "- / -" = none
  assert.deepEqual(got.ori, row(66, '2027-10-24'))      // 24.10.27 is 24 Oct 2027 (day first)
  assert.deepEqual(got.pedas, row(65, '2027-04-22'))
  assert.deepEqual(got.cashew, row(56, '2027-07-30'))
  assert.deepEqual(got.almond, row(45, '2027-07-30'))
  assert.deepEqual(got.pistachio, row(27, '2027-07-30')) // "27/ 30.07.27": 27 is the quantity
  assert.deepEqual(got.mix, row(30, '2027-07-30'))
  assert.deepEqual(got.sos, row(45, '2027-01-13'))
  assert.deepEqual(got['f-ori'], row(16))
  assert.deepEqual(got['f-pedas'], row(0))
  assert.deepEqual(got['f-sweet'], row(16))             // bare 4 in the "(Carton)" block
  assert.deepEqual(got['f-kuah'], row(1))               // "1 & 1/5": whole gallon only, flagged
  assert.deepEqual(got['f-tong'], row(0))
  assert.ok(kinds(LRT_BANGSAR, 'kuah').includes('dashZero'))
  assert.ok(kinds(LRT_BANGSAR, 'f-kuah').includes('extraText'))
  assert.ok(kinds(LRT_BANGSAR, 'f-sweet').includes('assumedCartons'))
  assert.deepEqual(r.unmatched.map((u) => u.name), ['Dried Red Dragon 50gm'])
  assert.equal(r.outletName, null)                      // no "Outlet ..." line: the name check is skipped
  assert.equal(outletMatches(r.outletName, 'LRT Bangsar'), null)
})

test('dates are always day first, and a quantity in front of the date is not part of it', () => {
  const one = (v) => toRows(parseStockMessage(`2. Serbuk Asam Boi Ori 150gm : ${v}`, products, { today: '2026-12-02' }).entries).ori
  assert.deepEqual(one('66 / 24.10.27'), row(66, '2027-10-24'))
  assert.deepEqual(one('66 / 24/10/27'), row(66, '2027-10-24'))
  assert.deepEqual(one('66/24/10/27'), row(66, '2027-10-24'))
  assert.deepEqual(one('5/10/09/27'), row(5, '2027-09-10'))
  assert.deepEqual(one('7 / 03.04.27'), row(7, '2027-04-03'))   // 3 April, never 4 March
  assert.deepEqual(one('7 / 3-4-2027'), row(7, '2027-04-03'))
  assert.deepEqual(one('(24.10.27) 66'), row(66, '2027-10-24'))
})

test('expiry date already past is flagged', () => {
  const r = parseStockMessage('1. Kuah Rojak 490gm : 2ctn/030925', products, { today: '2026-12-02' })
  assert.ok(r.entries[0].warnings.some((w) => w.kind === 'pastDate'))
})

test('outlet name check ignores spacing, case and punctuation', () => {
  assert.equal(outletMatches('Nu Sentral', 'NU Sentral'), true)
  assert.equal(outletMatches('Central I-city', 'Central i-City'), true)
  assert.equal(outletMatches('Aeon Shah Alam', 'AEON Shah Alam'), true)
  assert.equal(outletMatches('Empire Subang', 'NU Sentral'), false)
  assert.equal(outletMatches(null, 'NU Sentral'), null)
})

test('garbage in: nothing matched, nothing filled', () => {
  const r = run('hello, stock ok')
  assert.equal(r.entries.length, 0)
  assert.equal(r.missing.length, products.length)
})
