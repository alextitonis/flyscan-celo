"""Fly Scan's own buy-and-sell simulation for Celo (2026-12-17).

GoPlus and honeypot.is don't cover Celo, so a Celo token's "can a fresh holder sell it?" is answered here: SellProbe
(src/SellProbe.sol) runs inside ONE eth_call, its code and a small balance of the pool's other token
put at a made-up address by a state override. It buys, then sells everything that arrived back into the same pool, and
reports where it stopped and what each leg lost. Nothing is sent, signed or spent.

    probe(token) -> {"ok": bool, "why": str | None, "buy_tax_bps", "sell_tax_bps", "round_trip_bps", "pool", ...}

`why` is None when the round trip is clean, else the reason in one line.
"""
from __future__ import annotations

import re
import threading
import time

import requests
from eth_abi import decode, encode
from eth_utils import keccak

from celoprobe_code import CODE

CHAIN_ID = 42220
RPCS = ["https://forno.celo.org", "https://celo.drpc.org"]
CELO = "0x471ece3750da237f93b8e339c536989b8978a438"     # the native coin's ERC-20 face: its balanceOf is the account's balance
PROBE = "0x00000000000000000000000000000000005ca9e5"    # made up: nothing lives here on Celo
CALLER = "0x000000000000000000000000000000000000f1a5"
PAIRS = "https://api.dexscreener.com/token-pairs/v1/celo/{addr}"
TRADE_BPS = 20              # the buy spends 0.2% of the pool's quote side: a realistic small trade, little price impact
V2_FEE_BPS = 30             # Ubeswap and Sushi v2 pairs
MAX_TAX_BPS = 1_000         # over 10% is taxed away
POOLS_TRIED = 3

SEL = {"token0": "0x0dfe1681", "token1": "0xd21220a7", "getReserves": "0x0902f1ac", "slot0": "0x3850c7bd",
       "balanceOf": "0x70a08231", "getAmountOut": "0xf140a35a"}
RESULT = "(uint8,bytes,uint256,uint256,uint256,uint256,uint256)"
_PROBE_V2 = keccak(text="probeV2(address,address,address,uint256,uint256,bool)")[:4]
_PROBE_V3 = keccak(text="probeV3(address,address,address,uint256)")[:4]
# OpenZeppelin 5's ERC20 keeps balances in a namespaced slot (ERC-7201 "openzeppelin.storage.ERC20")
OZ5_ERC20 = 0x52c63247e1f47db19d5ce0460030c497f067ca4cebf71ba98eeadabe20bace00

_slots: dict[str, tuple[tuple[str, int], int] | None] = {}   # quote token -> how its balances are stored (found once)
_lock = threading.Lock()


class RpcError(Exception):
    pass


def rpc(method: str, params: list, post=requests.post):
    last = None
    for url in RPCS:
        try:
            r = post(url, json={"jsonrpc": "2.0", "id": 1, "method": method, "params": params}, timeout=20)
            j = r.json()
        except Exception as e:
            last = e
            continue
        if "error" in j:
            raise RpcError(str(j["error"]))       # a real answer (a revert, a bad override): no point asking the next RPC
        return j["result"]
    raise RpcError(f"no Celo RPC answered: {last}")


def _call(to: str, data: str, override: dict | None = None, post=requests.post) -> str:
    params = [{"from": CALLER, "to": to, "data": data, "gas": hex(30_000_000)}, "latest"]
    if override:
        params.append(override)
    return rpc("eth_call", params, post)


def _word(addr: str) -> bytes:
    return bytes(12) + bytes.fromhex(addr[2:].lower())


def _addr_of(c: str, sel: str, post=requests.post) -> str | None:
    try:
        out = _call(c, sel, post=post)
    except RpcError:
        return None
    return "0x" + out[-40:].lower() if out and len(out) >= 66 else None


def _balance(token: str, who: str, override: dict | None = None, post=requests.post) -> int:
    out = _call(token, SEL["balanceOf"] + _word(who).hex(), override, post)
    return int(out, 16) if out and out != "0x" else 0


def rpc_batch(calls: list[tuple[str, list]], post=requests.post) -> list:
    """Several calls in one request; each answer is its result, or an RpcError for a call that failed."""
    body = [{"jsonrpc": "2.0", "id": i, "method": m, "params": p} for i, (m, p) in enumerate(calls)]
    last = None
    for url in RPCS:
        try:
            got = post(url, json=body, timeout=30).json()
        except Exception as e:
            last = e
            continue
        if not isinstance(got, list):
            last = got
            continue
        by = {r.get("id"): r for r in got}
        return [by[i]["result"] if i in by and "result" in by[i] else RpcError(str((by.get(i) or {}).get("error")))
                for i in range(len(calls))]
    raise RpcError(f"no Celo RPC answered the batch: {last}")


def _slot_layouts():
    """Where tokens keep mapping(address => uint256) balances: Solidity slots (OpenZeppelin 4's upgradeable ERC20 sits
    at 51 behind its gaps), Vyper's reversed key, and OpenZeppelin 5's namespaced slot."""
    for s in range(0, 111):
        yield ("sol", s)
    for s in range(0, 11):
        yield ("vy", s)
    yield ("sol", OZ5_ERC20)


def _key(layout: tuple[str, int], holder: str) -> str:
    h, s = _word(holder), layout[1].to_bytes(32, "big")
    return "0x" + keccak(h + s if layout[0] == "sol" else s + h).hex()


MARKER = 10**30         # written into a candidate slot; a balanceOf that moves with it found the right one


def find_slot(token: str, post=requests.post) -> tuple[tuple[str, int], int] | None:
    """How `token` stores balances: (layout, what balanceOf reads when that slot holds MARKER). Share-based tokens
    (stCELO) read a different figure than the slot holds; the ratio lets _funding write enough shares."""
    token = token.lower()
    with _lock:
        if token in _slots:
            return _slots[token]
    data = SEL["balanceOf"] + _word(PROBE).hex()
    base = {"from": CALLER, "to": token, "data": data}
    word = "0x" + MARKER.to_bytes(32, "big").hex()
    layouts = list(_slot_layouts())
    found = None
    try:
        plain = rpc("eth_call", [base, "latest"], post)
        plain = int(plain, 16) if plain and plain != "0x" else 0
        for i in range(0, len(layouts), 40):
            chunk = layouts[i:i + 40]
            got = rpc_batch([("eth_call", [base, "latest", {token: {"stateDiff": {_key(l, PROBE): word}}}]) for l in chunk], post)
            for layout, r in zip(chunk, got):
                if isinstance(r, str) and r not in ("0x", "") and int(r, 16) > plain:
                    found = (layout, int(r, 16) - plain)
                    break
            if found:
                break
    except RpcError:
        return None                                    # an RPC problem: don't remember "no slot"
    with _lock:
        _slots[token] = found
    return found


def _funding(quote: str, amount: int, post=requests.post) -> dict | None:
    """The state override that gives PROBE at least `amount` of `quote` (and its code)."""
    probe = {"code": CODE}
    if quote == CELO:
        probe["balance"] = hex(amount)
        return {PROBE: probe}
    hit = find_slot(quote, post)
    if hit is None:
        return None
    layout, reads = hit
    raw = -(-amount * MARKER // reads) + 1             # shares that read as at least `amount`
    if raw >= 2**256:
        return None
    return {PROBE: probe, quote: {"stateDiff": {_key(layout, PROBE): "0x" + raw.to_bytes(32, "big").hex()}}}


def pools(token: str, get=requests.get) -> list[dict]:
    """Celo pools holding `token`, deepest first (DexScreener). Uniswap v4 pools have no address of their own: skipped."""
    try:
        r = get(PAIRS.format(addr=token), timeout=10)
        rows = r.json() if r.ok else []
    except Exception:
        rows = []
    if isinstance(rows, dict):
        rows = rows.get("pairs") or []
    out = [p for p in rows if p.get("chainId") == "celo" and re.fullmatch(r"0x[0-9a-fA-F]{40}", str(p.get("pairAddress") or ""))]
    return sorted(out, key=lambda p: float((p.get("liquidity") or {}).get("usd") or 0), reverse=True)


def _kind(pool: str, t0: str | None, post=requests.post) -> str | None:
    """v2 (reserves), solidly (v2 with getAmountOut), v3 (slot0) or None."""
    try:
        res = _call(pool, SEL["getReserves"], post=post)
        if res and len(res) >= 130:
            try:
                _call(pool, SEL["getAmountOut"] + encode(["uint256", "address"], [10**6, t0 or CELO]).hex(), post=post)
                return "solidly"
            except RpcError:
                return "v2"
    except RpcError:
        pass
    try:
        if len(_call(pool, SEL["slot0"], post=post)) >= 66:
            return "v3"
    except RpcError:
        pass
    return None


def _trade_size(pool: str, kind: str, token: str, quote: str, post=requests.post) -> int:
    if kind in ("v2", "solidly"):
        res = _call(pool, SEL["getReserves"], post=post)
        r0, r1 = int(res[2:66], 16), int(res[66:130], 16)
        t0 = _addr_of(pool, SEL["token0"], post)
        reserve = r1 if t0 == token else r0
    else:
        reserve = _balance(quote, pool, post=post)
    return reserve * TRADE_BPS // 10_000


def _bps(lost: int, of: int) -> int:
    return max(0, min(10_000, round(lost * 10_000 / of))) if of > 0 else 0


def probe_pool(token: str, p: dict, post=requests.post) -> dict:
    """One round trip through one pool."""
    pool = p["pairAddress"].lower()
    out = {"pool": pool, "dex": p.get("dexId"), "liquidity_usd": (p.get("liquidity") or {}).get("usd")}
    t0, t1 = _addr_of(pool, SEL["token0"], post), _addr_of(pool, SEL["token1"], post)
    kind = _kind(pool, t0, post)
    if not kind or token not in (t0, t1):
        return {**out, "stage": None, "skip": "not a v2 or v3 pool of this token"}
    quote = t1 if t0 == token else t0
    size = _trade_size(pool, kind, token, quote, post)
    if size <= 0:
        return {**out, "kind": kind, "stage": None, "skip": "an empty pool"}
    override = _funding(quote, size * 2, post)
    if override is None:
        return {**out, "kind": kind, "stage": None, "skip": f"couldn't fund the probe with {quote}"}
    if kind == "v3":
        data = _PROBE_V3 + encode(["address", "address", "address", "uint256"], [pool, token, quote, size])
    else:
        data = _PROBE_V2 + encode(["address", "address", "address", "uint256", "uint256", "bool"],
                                  [pool, token, quote, size, V2_FEE_BPS, kind == "solidly"])
    try:
        raw = _call(PROBE, "0x" + data.hex(), override, post)
    except RpcError as e:
        return {**out, "kind": kind, "quote": quote, "stage": None, "skip": f"the simulation itself failed: {e}"[:300]}
    (stage, reason, t_exp, t_got, t_arrived, q_exp, q_got), = decode([RESULT], bytes.fromhex(raw[2:]))
    out.update(kind=kind, quote=quote, quote_in=str(size), stage=stage, reason="0x" + reason.hex() if reason else None,
               token_expected=str(t_exp), token_received=str(t_got))
    if stage == 0:
        out.update(buy_tax_bps=_bps(t_exp - t_got, t_exp),
                   # v2: what didn't reach the pool, and what the pool's payout fell short; v3: no transfer tax can pass
                   sell_tax_bps=_bps(t_got - t_arrived, t_got) if kind != "v3" else 0,
                   round_trip_bps=_bps(size - q_got, size), quote_out=str(q_got))
    return out


def _reason_text(hexdata: str | None) -> str:
    """A revert's Error(string) message, if it has one."""
    if hexdata and hexdata.startswith("0x08c379a0") and len(hexdata) > 138:
        try:
            return decode(["string"], bytes.fromhex(hexdata[10:]))[0][:120]
        except Exception:
            pass
    return ""


def probe(token: str, get=requests.get, post=requests.post) -> dict:
    """The round trip through the token's deepest pools: sold through any one of them counts as sellable (a v3 pool
    refuses fee-on-transfer tokens, which still sell on a v2 pair)."""
    token = token.lower()
    tried = []
    for p in pools(token, get)[:POOLS_TRIED]:
        r = probe_pool(token, p, post)
        tried.append(r)
        if r.get("stage") == 0:
            break
    done = next((r for r in tried if r.get("stage") == 0), None)
    ran = [r for r in tried if r.get("stage") is not None]
    base = {"chain": "celo", "token": token, "tried": tried, "at": time.time()}
    if done:
        tax = max(done["buy_tax_bps"], done["sell_tax_bps"])
        why = None
        if done["sell_tax_bps"] > MAX_TAX_BPS:
            why = f"fly.ai's simulation: a sale is taxed {done['sell_tax_bps'] / 100:.0f}%"
        elif done["buy_tax_bps"] > MAX_TAX_BPS:
            why = f"fly.ai's simulation: a buy is taxed {done['buy_tax_bps'] / 100:.0f}%"
        return {**base, "ok": why is None, "why": why, "answered": True, "pool": done["pool"], "dex": done["dex"],
                "kind": done["kind"], "buy_tax_bps": done["buy_tax_bps"], "sell_tax_bps": done["sell_tax_bps"],
                "round_trip_bps": done["round_trip_bps"], "taxed": tax > 0}
    if any(r["stage"] in (2, 3) for r in ran):
        r = next(r for r in ran if r["stage"] in (2, 3))
        msg = _reason_text(r.get("reason"))
        return {**base, "ok": False, "answered": True, "pool": r["pool"], "dex": r["dex"], "kind": r["kind"],
                "why": "fly.ai's simulation: the sale fails" + (f" ({msg})" if msg else ""),
                "buy_tax_bps": None, "sell_tax_bps": 10_000, "round_trip_bps": 10_000}
    if ran:                                                  # every buy failed: trading closed, limits, a broken pool
        r = ran[0]
        msg = _reason_text(r.get("reason"))
        return {**base, "ok": None, "answered": True, "pool": r["pool"], "dex": r["dex"], "kind": r["kind"],
                "why": "fly.ai's simulation: the buy fails" + (f" ({msg})" if msg else ""), "buy_failed": True,
                "buy_tax_bps": None, "sell_tax_bps": None, "round_trip_bps": None}
    return {**base, "ok": None, "answered": False, "why": None,
            "skip": "; ".join(r.get("skip", "") for r in tried) or "no Celo pool with an address (v2 or v3)"}
