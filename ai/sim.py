"""MGridBS bundle simulator on M1 bid bars (numba).

One bundle = first order at the open of M1 bar i0 + grid limit legs, same rules as
MGridBS.mq5 v1.21:
  SL0  = swing (M1, last `swing_n` bars incl. entry bar open) -/+ buffer, widened to >= min_sl
  legs = grid_legs (always full: SL distance is >= min_sl = full distance)
  grid = legs spread evenly entry -> SL (step = span / (legs+1)), lot 0.01 each
  TP   = entry +/- rr * |entry - SL0|, same on every leg
  BE   = least-profit entry (= first order) in profit >= be_trig -> SL = entry +/- be_lock,
         grid pendings removed (no more fills)
Pessimistic inside a bar: adverse side (fills, SL) first, then favourable (TP, BE),
then the close is re-checked against a break-even SL set in that bar.
Bars are BID; ask = bid + spread * pt.
"""
import numpy as np
from numba import njit

TP, SL, BE_SL, TIMEOUT, NODATA = 1, 2, 3, 4, 0


@njit(cache=True)
def sim_core(i0, is_buy, o, h, l, c, spr, pt, ck, rec_i, rec_v,
             swing_n=50, swing_buf=200.0, min_sl=8000.0, grid_legs=7, rr=1.5,
             be_trig=1000.0, be_lock=50.0, horizon=7200, usd_per_pt=0.01):
    """Returns (pnl_usd, n_filled_legs, reason, exit_index, sl_dist_pts, n_records).
    If rec_i is non-empty: at the close of every M1 bar with ck[i] (= an M5 close) while the
    bundle is still open, record bar index and state [upnl_usd, fills, be_done, sl, tp, entry]."""
    nrec = 0
    n = o.shape[0]
    if i0 < swing_n or i0 >= n - 1:
        return 0.0, 0, NODATA, i0, 0.0, 0
    s0 = spr[i0] * pt
    entry = o[i0] + s0 if is_buy else o[i0]

    # swing over the last swing_n-1 closed M1 bars + the entry bar (only its open is known)
    if is_buy:
        sw = o[i0]
        for k in range(i0 - swing_n + 1, i0):
            if l[k] < sw:
                sw = l[k]
        sl = sw - swing_buf * pt
        if entry - sl < min_sl * pt:
            sl = entry - min_sl * pt
    else:
        sw = o[i0]
        for k in range(i0 - swing_n + 1, i0):
            if h[k] > sw:
                sw = h[k]
        sl = sw + swing_buf * pt
        if sl - entry < min_sl * pt:
            sl = entry + min_sl * pt
    sl_dist = abs(entry - sl)
    tp = entry + rr * sl_dist if is_buy else entry - rr * sl_dist

    # grid prices (stops level floor = 1 point)
    span = (entry - (sl + pt)) if is_buy else ((sl - pt) - entry)
    step = span / (grid_legs + 1)
    gp = np.empty(grid_legs)
    for g in range(grid_legs):
        gp[g] = entry - step * (g + 1) if is_buy else entry + step * (g + 1)
    filled = np.zeros(grid_legs, dtype=np.bool_)
    fill_px = np.zeros(grid_legs)
    nfill = 0
    worst = entry          # least-profit entry: grid legs are always better than the first
    be_done = False

    last = min(n - 1, i0 + horizon)
    for i in range(i0, last + 1):
        s = spr[i] * pt
        oi = o[i]
        if is_buy:
            # adverse: fills then SL
            if not be_done:
                for g in range(grid_legs):
                    if not filled[g] and l[i] + s <= gp[g]:
                        filled[g] = True
                        fill_px[g] = min(gp[g], oi + s) if i > i0 else gp[g]
                        nfill += 1
            if l[i] <= sl:
                ex = min(sl, oi) if i > i0 else sl
                return _pnl(True, entry, fill_px, filled, ex, pt, usd_per_pt), nfill, (BE_SL if be_done else SL), i, sl_dist / pt, nrec
            # favourable: TP then BE
            if h[i] >= tp:
                ex = max(tp, oi) if i > i0 else tp
                return _pnl(True, entry, fill_px, filled, ex, pt, usd_per_pt), nfill, TP, i, sl_dist / pt, nrec
            if not be_done and (h[i] - worst) >= be_trig * pt:
                be_done = True
                nsl = worst + be_lock * pt
                if nsl > sl:
                    sl = nsl
                if c[i] <= sl:
                    return _pnl(True, entry, fill_px, filled, sl, pt, usd_per_pt), nfill, BE_SL, i, sl_dist / pt, nrec
        else:
            if not be_done:
                for g in range(grid_legs):
                    if not filled[g] and h[i] >= gp[g]:
                        filled[g] = True
                        fill_px[g] = max(gp[g], oi) if i > i0 else gp[g]
                        nfill += 1
            if h[i] + s >= sl:
                ex = max(sl, oi + s) if i > i0 else sl
                return _pnl(False, entry, fill_px, filled, ex, pt, usd_per_pt), nfill, (BE_SL if be_done else SL), i, sl_dist / pt, nrec
            if l[i] + s <= tp:
                ex = min(tp, oi + s) if i > i0 else tp
                return _pnl(False, entry, fill_px, filled, ex, pt, usd_per_pt), nfill, TP, i, sl_dist / pt, nrec
            if not be_done and (worst - (l[i] + s)) >= be_trig * pt:
                be_done = True
                nsl = worst - be_lock * pt
                if nsl < sl:
                    sl = nsl
                if c[i] + s >= sl:
                    return _pnl(False, entry, fill_px, filled, sl, pt, usd_per_pt), nfill, BE_SL, i, sl_dist / pt, nrec
        if rec_i.shape[0] > 0 and ck[i] and nrec < rec_i.shape[0]:
            exn = c[i] if is_buy else c[i] + s
            rec_i[nrec] = i
            rec_v[nrec, 0] = _pnl(is_buy, entry, fill_px, filled, exn, pt, usd_per_pt)
            rec_v[nrec, 1] = nfill
            rec_v[nrec, 2] = 1.0 if be_done else 0.0
            rec_v[nrec, 3] = sl
            rec_v[nrec, 4] = tp
            rec_v[nrec, 5] = entry
            nrec += 1
    # horizon reached: close at market
    ex = c[last] if is_buy else c[last] + spr[last] * pt
    return _pnl(is_buy, entry, fill_px, filled, ex, pt, usd_per_pt), nfill, TIMEOUT, last, sl_dist / pt, nrec


@njit(cache=True)
def sim_bundle(i0, is_buy, o, h, l, c, spr, pt, horizon=7200):
    """Returns (pnl_usd, n_filled_legs, reason, exit_index, sl_dist_pts)."""
    r = sim_core(i0, is_buy, o, h, l, c, spr, pt, np.zeros(1, np.bool_),
                 np.zeros(0, np.int64), np.zeros((0, 6)), horizon=horizon)
    return r[0], r[1], r[2], r[3], r[4]


@njit(cache=True)
def _pnl(is_buy, entry, fill_px, filled, ex, pt, usd_per_pt):
    d = (ex - entry) if is_buy else (entry - ex)
    for g in range(filled.shape[0]):
        if filled[g]:
            d += (ex - fill_px[g]) if is_buy else (fill_px[g] - ex)
    return d / pt * usd_per_pt


@njit(cache=True)
def sim_many(idx, is_buy, o, h, l, c, spr, pt, horizon):
    m = idx.shape[0]
    pnl = np.zeros(m); nf = np.zeros(m, np.int32); rs = np.zeros(m, np.int32)
    ex = np.zeros(m, np.int64); sd = np.zeros(m)
    for j in range(m):
        r = sim_bundle(idx[j], is_buy, o, h, l, c, spr, pt, horizon=horizon)
        pnl[j], nf[j], rs[j], ex[j], sd[j] = r
    return pnl, nf, rs, ex, sd
