// Pure calculation functions — no side effects, easy to reason about and test.

/** Sum of headcounts across every payment group in a session. */
export function totalHeadcount(groups) {
  return (groups || []).reduce((n, g) => n + (Number(g.headcount) || 0), 0)
}

/**
 * The shuttle lines used in a session — one per type, e.g. 9 × Mavis at ₱95
 * plus 5 × RSL at ₱110. Sessions saved before multi-shuttle support (or by an
 * older build of the app) only have the single shuttle_count / price pair, so
 * that is read as a one-line list.
 *
 * @returns {Array<{ type_id, name, count, price_each }>}
 */
export function shuttleLines(session) {
  if (Array.isArray(session?.shuttles) && session.shuttles.length) return session.shuttles
  const count = Number(session?.shuttle_count) || 0
  const price = Number(session?.shuttle_price_each) || 0
  if (!count && !price) return []
  return [{ type_id: session.shuttle_type_id ?? null, name: null, count, price_each: price }]
}

/** Total shuttles used and their combined cost across every line. */
export function shuttleTotals(lines) {
  return (lines || []).reduce(
    (acc, l) => {
      const count = Number(l.count) || 0
      acc.count += count
      acc.cost += count * (Number(l.price_each) || 0)
      return acc
    },
    { count: 0, cost: 0 }
  )
}

/**
 * Resolve the per-person court + shuttle rates for a session.
 * Both can be derived from session-level totals divided by the number of players.
 *
 * @param {Object} session - {
 *   court_fee_mode: 'per_person' | 'split',
 *   court_fee_per_slot,   // used when mode === 'per_person'
 *   court_fee_total,      // used when mode === 'split'
 *   shuttles,             // [{ type_id, name, count, price_each }] — see shuttleLines
 * }
 * @param {number} headTotal - sum of all headcounts in the session
 */
export function resolveRates(session, headTotal) {
  const players = Number(headTotal) > 0 ? Number(headTotal) : 0
  const divisor = players || 1 // avoid divide-by-zero; rates read as 0 anyway when there's no total

  const { count: shuttleCount, cost: shuttleTotalCost } = shuttleTotals(shuttleLines(session))
  const shuttleUnitCost = players ? shuttleTotalCost / divisor : 0

  const courtFeeTotal = Number(session.court_fee_total) || 0
  const courtUnitCost =
    session.court_fee_mode === 'split'
      ? players
        ? courtFeeTotal / divisor
        : 0
      : Number(session.court_fee_per_slot) || 0

  return { players, shuttleCount, shuttleTotalCost, shuttleUnitCost, courtFeeTotal, courtUnitCost }
}

const isGuestGroup = (g) => g.payer_status_snapshot === 'guest'

/** Sum of headcounts in payment groups whose payer is a regular. */
export function regularHeadcount(groups) {
  return totalHeadcount((groups || []).filter((g) => !isGuestGroup(g)))
}

/** True for a split line that only regulars share (guests pay none of it). */
export const isRegularsOnly = (e) => !e.payment_group_id && e.split_scope === 'regulars'

/**
 * Additional costs are free-form line items ({ label, amount, payment_group_id, split_scope }).
 * - payment_group_id set                        → charged in full to that one payment group
 * - payment_group_id null, split_scope everyone → split across everyone by headcount
 * - payment_group_id null, split_scope regulars → split across regulars only by headcount
 *
 * A negative `amount` is a credit: someone who bought the shuttles for the
 * group, or is carrying an overpayment forward. The arithmetic is identical —
 * it just subtracts instead of adds.
 *
 * @param {Array} extras
 * @param {number} headTotal - sum of all headcounts in the session
 * @param {number} [regularHead] - sum of regulars' headcounts in the session
 */
export function extrasSummary(extras, headTotal, regularHead = 0) {
  const list = extras || []
  const amt = (rows) => rows.reduce((s, e) => s + (Number(e.amount) || 0), 0)
  const split = list.filter((e) => !e.payment_group_id && !isRegularsOnly(e))
  const regularSplit = list.filter(isRegularsOnly)
  const direct = list.filter((e) => e.payment_group_id)
  const splitTotal = amt(split)
  const regularSplitTotal = amt(regularSplit)
  const directTotal = amt(direct)
  const players = Number(headTotal) > 0 ? Number(headTotal) : 0
  const regulars = Number(regularHead) > 0 ? Number(regularHead) : 0
  const splitUnit = players ? splitTotal / players : 0
  const regularSplitUnit = regulars ? regularSplitTotal / regulars : 0
  return { split, regularSplit, direct, splitTotal, regularSplitTotal, directTotal, splitUnit, regularSplitUnit }
}

/**
 * Extra-cost amount owed by one payment group: its own direct items + its
 * share of the everyone-split ones + (regulars only) its share of the
 * regulars-only ones.
 */
export function extrasForGroup(extras, group, headTotal, regularHead = 0) {
  const headcount = Number(group.headcount) || 0
  const { splitUnit, regularSplitUnit } = extrasSummary(extras, headTotal, regularHead)
  const directTotal = (extras || [])
    .filter((e) => e.payment_group_id === group.id)
    .reduce((s, e) => s + (Number(e.amount) || 0), 0)
  const splitShare = (splitUnit + (isGuestGroup(group) ? 0 : regularSplitUnit)) * headcount
  return { directTotal, splitShare, total: directTotal + splitShare }
}

/**
 * @param {Object} session - see resolveRates
 * @param {Object} group - { id, payer_status_snapshot, headcount }
 * @param {number} [headTotal] - sum of all headcounts in the session; defaults to this group's own headcount
 * @param {Array} [extras] - all additional-cost rows for the session
 * @param {number} [regularHead] - sum of regulars' headcounts; defaults to this group's own if it is a regular
 */
export function calcGroup(session, group, headTotal, extras, regularHead) {
  const headcount = Number(group.headcount) || 1
  const head = headTotal == null ? headcount : headTotal
  const regHead = regularHead == null ? (isGuestGroup(group) ? 0 : headcount) : regularHead

  const { shuttleUnitCost, courtUnitCost } = resolveRates(session, head)
  const ex = extrasForGroup(extras, group, head, regHead)

  const courtTotal = courtUnitCost * headcount
  const shuttleTotal = shuttleUnitCost * headcount
  const baseCost = courtTotal + shuttleTotal
  const actualCost = baseCost + ex.total

  const isGuest = group.payer_status_snapshot === 'guest'
  const amountToPay = isGuest
    ? session.guest_fixed_rate * headcount + ex.total
    : actualCost

  // Extra costs are pass-through (collected and paid straight back out), so
  // they don't affect the surplus a guest generates.
  const fundsGenerated = isGuest ? session.guest_fixed_rate * headcount - baseCost : 0

  return {
    courtUnitCost,
    shuttleUnitCost,
    courtTotal,
    shuttleTotal,
    extrasDirect: ex.directTotal,
    extrasSplitShare: ex.splitShare,
    extrasTotal: ex.total,
    baseCost,
    actualCost,
    amountToPay,
    fundsGenerated,
  }
}

export function calcSessionTotals(session, groups, extras) {
  const headTotal = totalHeadcount(groups)
  const regularHead = regularHeadcount(groups)
  return (groups || []).reduce(
    (acc, g) => {
      const r = calcGroup(session, g, headTotal, extras, regularHead)
      acc.totalCollected += r.amountToPay
      acc.totalFunds += r.fundsGenerated
      return acc
    },
    { totalCollected: 0, totalFunds: 0 }
  )
}

/**
 * Net effect of manual fund adjustments (rows of fund_withdrawals) on the
 * all-time balance: deposits add, withdrawals subtract. Rows without a kind
 * predate deposits and are withdrawals.
 */
export const netFundAdjustments = (rows) =>
  (rows || []).reduce(
    (sum, r) => sum + (r.kind === 'deposit' ? 1 : -1) * Number(r.amount),
    0
  )

export const money = (n) =>
  Number(n).toLocaleString('en-PH', { minimumFractionDigits: 2, maximumFractionDigits: 2 })

/** Peso amount that may legitimately be negative (credits, refunds owed). */
export const peso = (n) => {
  const v = Number(n) || 0
  return v < 0 ? `-₱${money(Math.abs(v))}` : `₱${money(v)}`
}
