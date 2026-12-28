// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// Fly Scan's buy-and-sell probe (2026-12-17, Celo): can a fresh holder sell this token, and what do the buy and the sale
/// lose to the token's own tax? GoPlus and honeypot.is don't cover Celo, so fly.ai simulates the round trip itself.
///
/// NEVER DEPLOYED and holds nothing: python/celoprobe.py runs it inside one eth_call, with this code and a small
/// quote-token balance put at a made-up address by a state override. Nothing is sent and nothing is spent; the chain
/// state the call sees is the real one.
///
/// One probe = buy `quoteIn` of the pool's other token, then sell everything that arrived back into the same pool.
/// Every external step is a low-level call, so a failing step is reported (stage + revert data) instead of reverting
/// the whole simulation:
///   stage 0  bought and sold
///   stage 1  the buy failed (trading closed, max-tx limits, a pool that won't swap)
///   stage 2  the token refused to move from the holder to the pool (the usual honeypot)
///   stage 3  the sale's swap failed after the token moved (v2), or the whole v3 sale failed
/// Pools: Uniswap v2 style pairs (Ubeswap, Sushi; `solidly` for Velodrome-style pairs with getAmountOut) and Uniswap v3
/// style pools (Uniswap v3, Ubeswap v3, Velodrome Slipstream: all call uniswapV3SwapCallback).
contract SellProbe {
    struct Result {
        uint8 stage;
        bytes reason;           // the failing call's revert data
        uint256 tokenExpected;  // the token the buy should deliver: the v2 formula, or what the v3 pool sent
        uint256 tokenReceived;  // what reached the holder (less = a buy tax)
        uint256 tokenArrived;   // v2: what reached the pool when sold (less than tokenReceived = a transfer tax)
        uint256 quoteExpected;  // v2: the formula on what arrived; v3: what the pool sent
        uint256 quoteReceived;  // what the sale paid the holder
    }

    uint160 private constant MIN_SQRT = 4295128740;                                          // TickMath.MIN_SQRT_RATIO + 1
    uint160 private constant MAX_SQRT = 1461446703485210103287273052203988822378723970341;   // MAX_SQRT_RATIO - 1
    uint256 private constant CUSHION_BPS = 20;  // asked a little under the formula, so a pool fee above `feeBps` can't fail K

    address private pool;                      // the pool whose callback may take payment (set for the call's length)

    // ------------------------------------------------------------------ Uniswap v2 style pairs
    function probeV2(address pair, address token, address quote, uint256 quoteIn, uint256 feeBps, bool solidly)
        external returns (Result memory r)
    {
        bool tokenIs0 = _addr(pair, 0x0dfe1681) == token;            // token0()
        // buy
        (uint256 rQ, uint256 rT) = _reserves(pair, tokenIs0);
        if (!_send(quote, pair, quoteIn, r)) { r.stage = 1; return r; }
        uint256 inQ = _bal(quote, pair) - rQ;
        r.tokenExpected = solidly ? _solidlyOut(pair, inQ, quote) : _v2Out(inQ, rQ, rT, feeBps + CUSHION_BPS);
        if (r.tokenExpected == 0) { r.stage = 1; return r; }
        uint256 before = _bal(token, address(this));
        if (!_v2Swap(pair, tokenIs0, r.tokenExpected, r)) { r.stage = 1; return r; }
        r.tokenReceived = _bal(token, address(this)) - before;
        if (r.tokenReceived == 0) { r.stage = 1; return r; }
        // sell
        (rQ, rT) = _reserves(pair, tokenIs0);
        if (!_send(token, pair, r.tokenReceived, r)) { r.stage = 2; return r; }
        r.tokenArrived = _bal(token, pair) - rT;
        r.quoteExpected = solidly ? _solidlyOut(pair, r.tokenArrived, token) : _v2Out(r.tokenArrived, rT, rQ, feeBps + CUSHION_BPS);
        before = _bal(quote, address(this));
        if (r.quoteExpected == 0 || !_v2Swap(pair, !tokenIs0, r.quoteExpected, r)) { r.stage = 3; return r; }
        r.quoteReceived = _bal(quote, address(this)) - before;
    }

    function _reserves(address pair, bool tokenIs0) private view returns (uint256 rQ, uint256 rT) {
        (bool ok, bytes memory d) = pair.staticcall(abi.encodeWithSelector(0x0902f1ac));   // getReserves()
        require(ok && d.length >= 64, "no reserves");
        (uint256 r0, uint256 r1) = abi.decode(d, (uint256, uint256));
        (rQ, rT) = tokenIs0 ? (r1, r0) : (r0, r1);
    }

    function _v2Out(uint256 amountIn, uint256 rIn, uint256 rOut, uint256 feeBps) private pure returns (uint256) {
        if (amountIn == 0 || rIn == 0 || rOut == 0 || feeBps >= 10_000) return 0;
        uint256 a = amountIn * (10_000 - feeBps);
        return a * rOut / (rIn * 10_000 + a);
    }

    function _solidlyOut(address pair, uint256 amountIn, address tokenIn) private view returns (uint256) {
        (bool ok, bytes memory d) = pair.staticcall(abi.encodeWithSelector(0xf140a35a, amountIn, tokenIn));  // getAmountOut(uint256,address)
        if (!ok || d.length < 32) return 0;
        return abi.decode(d, (uint256)) * (10_000 - CUSHION_BPS) / 10_000;
    }

    function _v2Swap(address pair, bool out0, uint256 amount, Result memory r) private returns (bool) {
        (uint256 a0, uint256 a1) = out0 ? (amount, uint256(0)) : (uint256(0), amount);
        (bool ok, bytes memory d) = pair.call(abi.encodeWithSelector(0x022c0d9f, a0, a1, address(this), bytes("")));  // swap
        if (!ok) r.reason = d;
        return ok;
    }

    // ------------------------------------------------------------------ Uniswap v3 style pools
    function probeV3(address v3pool, address token, address quote, uint256 quoteIn) external returns (Result memory r) {
        bool tokenIs0 = _addr(v3pool, 0x0dfe1681) == token;
        pool = v3pool;
        // buy: quote in, exact input
        uint256 before = _bal(token, address(this));
        (bool ok, int256 dToken,) = _v3Swap(v3pool, !tokenIs0, quoteIn, quote, tokenIs0, r);
        if (!ok || dToken >= 0) { r.stage = 1; pool = address(0); return r; }
        r.tokenExpected = uint256(-dToken);
        r.tokenReceived = _bal(token, address(this)) - before;
        if (r.tokenReceived == 0) { r.stage = 1; pool = address(0); return r; }
        // sell everything that arrived
        before = _bal(quote, address(this));
        int256 dQuote;
        (ok, , dQuote) = _v3Swap(v3pool, tokenIs0, r.tokenReceived, token, tokenIs0, r);
        pool = address(0);
        if (!ok || dQuote >= 0) { r.stage = 3; return r; }
        r.tokenArrived = r.tokenReceived;
        r.quoteExpected = uint256(-dQuote);
        r.quoteReceived = _bal(quote, address(this)) - before;
    }

    /// One exact-input swap; returns the pool's deltas as (token side, quote side).
    function _v3Swap(address v3pool, bool zeroForOne, uint256 amountIn, address payIn, bool tokenIs0, Result memory r)
        private returns (bool ok, int256 dToken, int256 dQuote)
    {
        bytes memory d;
        (ok, d) = v3pool.call(abi.encodeWithSelector(0x128acb08, address(this), zeroForOne, int256(amountIn),   // swap(...)
            zeroForOne ? MIN_SQRT : MAX_SQRT, abi.encode(payIn)));
        if (!ok || d.length < 64) { r.reason = d; return (false, 0, 0); }
        (int256 a0, int256 a1) = abi.decode(d, (int256, int256));
        (dToken, dQuote) = tokenIs0 ? (a0, a1) : (a1, a0);
    }

    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external { _pay(a0, a1, data); }
    function pancakeV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external { _pay(a0, a1, data); }
    function algebraSwapCallback(int256 a0, int256 a1, bytes calldata data) external { _pay(a0, a1, data); }

    function _pay(int256 a0, int256 a1, bytes calldata data) private {
        require(msg.sender == pool && pool != address(0), "not the pool");
        address payIn = abi.decode(data, (address));
        uint256 owed = uint256(a0 > 0 ? a0 : a1);
        (bool ok, bytes memory d) = payIn.call(abi.encodeWithSelector(0xa9059cbb, msg.sender, owed));
        if (!ok || (d.length != 0 && !abi.decode(d, (bool)))) {
            assembly { revert(add(d, 32), mload(d)) }    // the token's own refusal, so the caller sees why
        }
    }

    // ------------------------------------------------------------------ token helpers
    function _send(address t, address to, uint256 amount, Result memory r) private returns (bool) {
        (bool ok, bytes memory d) = t.call(abi.encodeWithSelector(0xa9059cbb, to, amount));   // transfer
        if (!ok || (d.length != 0 && (d.length < 32 || !abi.decode(d, (bool))))) { r.reason = d; return false; }
        return true;
    }

    function _bal(address t, address who) private view returns (uint256) {
        (bool ok, bytes memory d) = t.staticcall(abi.encodeWithSelector(0x70a08231, who));    // balanceOf
        return ok && d.length >= 32 ? abi.decode(d, (uint256)) : 0;
    }

    function _addr(address c, bytes4 sel) private view returns (address) {
        (bool ok, bytes memory d) = c.staticcall(abi.encodeWithSelector(sel));
        require(ok && d.length >= 32, "not a pool");
        return abi.decode(d, (address));
    }
}
