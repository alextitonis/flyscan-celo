// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SellProbe} from "../src/SellProbe.sol";

/// SellProbe against real Sushi v2 pairs on a Celo fork (2026-12-17): a clean token, a 5% tax, a 30% tax and a honeypot
/// that lets buys through and blocks sales. Run: forge test --match-contract SellProbeFork --fork-url https://forno.celo.org
interface IFactory { function createPair(address, address) external returns (address); }
interface IPair { function mint(address) external returns (uint256); }

contract Plain is ERC20 {
    constructor() ERC20("Quote", "Q") { _mint(msg.sender, 1e30); }
}

/// Takes `taxBps` of every move into or out of `pair` (the owner is exempt, so liquidity can be added).
contract Rug is ERC20 {
    address public pair;
    address immutable owner_;
    uint256 immutable taxBps;
    bool immutable blockSales;

    constructor(uint256 taxBps_, bool blockSales_) ERC20("Rug", "RUG") {
        owner_ = msg.sender; taxBps = taxBps_; blockSales = blockSales_;
        _mint(msg.sender, 1e27);
    }

    function setPair(address p) external { pair = p; }

    function _update(address from, address to, uint256 v) internal override {
        bool owner = from == owner_ || to == owner_;
        if (!owner && blockSales && to == pair) revert("sales are closed");
        if (!owner && taxBps > 0 && (to == pair || from == pair) && from != address(0)) {
            uint256 cut = v * taxBps / 10_000;
            super._update(from, owner_, cut);
            v -= cut;
        }
        super._update(from, to, v);
    }
}

contract SellProbeForkTest is Test {
    IFactory constant SUSHI = IFactory(0xc35DADB65012eC5796536bD9864eD8773aBc74C4);
    address constant PROBE = address(0x5CA9e5);
    Plain quote;

    function setUp() public {
        vm.createSelectFork(vm.envOr("CELO_RPC", string("https://forno.celo.org")));
        quote = new Plain();
        vm.etch(PROBE, type(SellProbe).runtimeCode);
        quote.transfer(PROBE, 1e24);
    }

    function _pool(address token) internal returns (address pair) {
        pair = SUSHI.createPair(token, address(quote));
        Rug(token).setPair(pair);
        ERC20(token).transfer(pair, 1e24);
        quote.transfer(pair, 1e24);
        IPair(pair).mint(address(this));
    }

    function _probe(Rug t) internal returns (SellProbe.Result memory) {
        address pair = _pool(address(t));
        return SellProbe(PROBE).probeV2(pair, address(t), address(quote), 2e21, 30, false);
    }

    function test_clean() public {
        SellProbe.Result memory r = _probe(new Rug(0, false));
        assertEq(r.stage, 0);
        assertEq(r.tokenReceived, r.tokenExpected);              // no buy tax
        assertEq(r.tokenArrived, r.tokenReceived);               // no sell tax
        assertGt(r.quoteReceived, 2e21 * 98 / 100);              // two 0.3% fees + the cushion + a little impact
    }

    function test_taxed() public {
        SellProbe.Result memory r = _probe(new Rug(500, false));
        assertEq(r.stage, 0);
        assertApproxEqAbs((r.tokenExpected - r.tokenReceived) * 10_000 / r.tokenExpected, 500, 1);   // 5% on the buy
        assertApproxEqAbs((r.tokenReceived - r.tokenArrived) * 10_000 / r.tokenReceived, 500, 1);    // 5% on the sale
    }

    function test_heavyTax() public {
        SellProbe.Result memory r = _probe(new Rug(3_000, false));
        assertEq(r.stage, 0);
        assertApproxEqAbs((r.tokenReceived - r.tokenArrived) * 10_000 / r.tokenReceived, 3_000, 1);
        assertLt(r.quoteReceived, 2e21 / 2);
    }

    function test_honeypot() public {
        SellProbe.Result memory r = _probe(new Rug(0, true));
        assertEq(r.stage, 2);                                    // bought fine, the token refused the sale
        assertGt(r.tokenReceived, 0);
        assertEq(r.quoteReceived, 0);
        assertEq(r.reason, abi.encodeWithSignature("Error(string)", "sales are closed"));
    }

    function test_noBuy() public {
        Rug t = new Rug(0, false);
        address pair = _pool(address(t));
        SellProbe.Result memory r = SellProbe(PROBE).probeV2(pair, address(t), address(quote), 1e40, 30, false);
        assertEq(r.stage, 1);                                    // the probe can't pay: the buy fails, reported not reverted
    }
}
