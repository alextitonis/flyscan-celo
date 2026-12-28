// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {FlyScanVerdicts} from "../src/FlyScanVerdicts.sol";

contract FlyScanVerdictsTest is Test {
    FlyScanVerdicts v;
    address owner = address(0xA11CE);
    address rep = address(0xBEEF);
    address token = address(0x7070);

    function setUp() public {
        vm.warp(1_800_000_000);
        v = FlyScanVerdicts(address(new TransparentUpgradeableProxy(address(new FlyScanVerdicts()), owner,
            abi.encodeCall(FlyScanVerdicts.initialize, (owner, rep)))));
    }

    function _v(uint8 verdict, uint40 at) internal pure returns (FlyScanVerdicts.Verdict memory) {
        return FlyScanVerdicts.Verdict(verdict, 120, 9_900, 9_950, at, address(0x9001), keccak256("report"));
    }

    function test_postAndRead() public {
        vm.prank(rep);
        v.post(token, _v(3, uint40(block.timestamp)));
        FlyScanVerdicts.Verdict memory got = v.verdictOf(token);
        assertEq(got.verdict, 3);
        assertEq(got.sellTaxBps, 9_900);
        assertEq(got.pool, address(0x9001));
        assertEq(v.checked(), 1);
        assertTrue(v.isDanger(token, 1 days));
        vm.warp(block.timestamp + 2 days);
        assertFalse(v.isDanger(token, 1 days));
        assertTrue(v.isDanger(token, 0));
    }

    function test_onlyReporter() public {
        vm.expectRevert(FlyScanVerdicts.NotReporter.selector);
        v.post(token, _v(1, uint40(block.timestamp)));
        vm.prank(address(0xBAD));
        vm.expectRevert();
        v.setReporter(address(0xBAD), true);
        vm.prank(owner);
        v.setReporter(address(0xBAD), true);
        vm.prank(address(0xBAD));
        v.post(token, _v(1, uint40(block.timestamp)));
    }

    function test_newerReplacesOlderRefused() public {
        vm.startPrank(rep);
        v.post(token, _v(1, uint40(block.timestamp - 10)));
        v.post(token, _v(3, uint40(block.timestamp)));
        vm.expectRevert(FlyScanVerdicts.Stale.selector);
        v.post(token, _v(1, uint40(block.timestamp - 5)));
        vm.expectRevert(FlyScanVerdicts.Stale.selector);       // too far in the future
        v.post(token, _v(1, uint40(block.timestamp + 16 minutes)));
        v.post(token, _v(2, uint40(block.timestamp + 60)));       // a reporter clock a minute ahead is fine
        vm.stopPrank();
        assertEq(v.verdictOf(token).verdict, 2);
        assertEq(v.checked(), 1);
    }

    function test_badValues() public {
        vm.startPrank(rep);
        vm.expectRevert(FlyScanVerdicts.BadVerdict.selector);
        v.post(token, _v(4, uint40(block.timestamp)));
        FlyScanVerdicts.Verdict memory x = _v(1, uint40(block.timestamp));
        x.sellTaxBps = 10_001;
        vm.expectRevert(FlyScanVerdicts.BadVerdict.selector);
        v.post(token, x);
        vm.stopPrank();
    }

    function test_many() public {
        address[] memory ts = new address[](2);
        ts[0] = token; ts[1] = address(0x7071);
        FlyScanVerdicts.Verdict[] memory vs = new FlyScanVerdicts.Verdict[](2);
        vs[0] = _v(1, uint40(block.timestamp)); vs[1] = _v(2, uint40(block.timestamp));
        vm.prank(rep);
        v.postMany(ts, vs);
        FlyScanVerdicts.Verdict[] memory got = v.verdictsOf(ts);
        assertEq(got[0].verdict, 1);
        assertEq(got[1].verdict, 2);
        assertEq(v.checked(), 2);
        vm.prank(rep);
        vm.expectRevert(FlyScanVerdicts.Lengths.selector);
        v.postMany(ts, new FlyScanVerdicts.Verdict[](1));
    }

    function test_initOnce() public {
        vm.expectRevert();
        v.initialize(address(1), address(2));
    }
}
