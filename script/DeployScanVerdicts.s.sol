// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {FlyScanVerdicts} from "../src/FlyScanVerdicts.sol";

/// FlyScanVerdicts on Celo (2026-12-17): Fly Scan's rug verdicts, readable by any agent or
/// contract. Behind a TransparentUpgradeableProxy whose ProxyAdmin is owned by OWNER. REPORTER
/// is the wallet that posts verdicts.
///
///   OWNER=0x... REPORTER=0x... forge script script/DeployScanVerdicts.s.sol --rpc-url https://forno.celo.org \
///     --broadcast --private-key <deployer>
///
/// Then verify on Celoscan / Sourcify.
contract DeployScanVerdicts is Script {
    bytes32 constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;

    function run() external returns (FlyScanVerdicts v) {
        address owner = vm.envAddress("OWNER");
        address rep = vm.envAddress("REPORTER");
        require(block.chainid == 42220 || block.chainid == 11142220 || block.chainid == 31337, "Celo, Celo Sepolia or a local node");
        vm.startBroadcast();
        v = FlyScanVerdicts(address(new TransparentUpgradeableProxy(address(new FlyScanVerdicts()), owner,
            abi.encodeCall(FlyScanVerdicts.initialize, (owner, rep)))));
        vm.stopBroadcast();
        console.log("FlyScanVerdicts (proxy)", address(v));
        console.log("  ProxyAdmin (owned by OWNER)", address(uint160(uint256(vm.load(address(v), ADMIN_SLOT)))));
        console.log("  reporter", rep);
        console.log("  block", block.number);
    }
}
