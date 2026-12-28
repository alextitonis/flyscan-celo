// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";

/// Fly Scan's rug verdicts on chain (2026-12-17, Celo first).
///
/// Fly Scan checks a token (a simulated buy and sale from a fresh holder, see SellProbe.sol, plus its pool's depth and
/// age) and writes the answer here, so any agent, wallet or contract can read it for free before it buys:
///
///     (uint8 verdict, , , , uint40 at, , ) = verdicts.verdictOf(token);
///     require(!verdicts.isDanger(token, 7 days), "Fly Scan: can't be sold");
///
/// The full report a verdict came from is JSON; `reportHash` is keccak256 of its bytes, so a report anyone was handed
/// can be checked against the chain. Only reporters the owner names can write; a newer check of the same token
/// replaces the older one (every one stays in the VerdictPosted events).
///
/// Behind a TransparentUpgradeableProxy whose ProxyAdmin is owned by the owner.
contract FlyScanVerdicts is Initializable, OwnableUpgradeable {
    uint8 public constant UNKNOWN = 0;   // never checked, or the checks had no answer
    uint8 public constant CLEAR = 1;     // bought and sold back, no tax, a pool of some depth
    uint8 public constant CAUTION = 2;   // a tax, a thin or day-old pool, a buy that failed
    uint8 public constant DANGER = 3;    // the sale fails, or is taxed away

    struct Verdict {
        uint8 verdict;
        uint16 buyTaxBps;        // what the buy lost to the token itself (10000 = all)
        uint16 sellTaxBps;       // what the sale lost to the token itself
        uint16 roundTripBps;     // buy then sell, all in: tax + pool fees + price impact
        uint40 at;               // when the check ran (unix seconds)
        address pool;            // the pool the round trip used
        bytes32 reportHash;      // keccak256 of the report's JSON bytes
    }

    mapping(address token => Verdict) private latest;
    mapping(address => bool) public reporter;
    uint256 public checked;      // tokens with at least one verdict
    /// A check is stamped by the reporter's clock, a block by the sequencer's: a stamp this far past the block is still
    /// taken (a gas estimate runs against the latest block, seconds behind the reporter).
    uint256 public constant CLOCK_SLACK = 15 minutes;

    event VerdictPosted(address indexed token, uint8 indexed verdict, uint16 buyTaxBps, uint16 sellTaxBps,
        uint16 roundTripBps, address pool, bytes32 reportHash, uint40 at);
    event ReporterSet(address indexed who, bool allowed);

    error NotReporter();
    error BadVerdict();
    error Stale();
    error Lengths();

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() { _disableInitializers(); }

    function initialize(address owner_, address reporter_) external initializer {
        __Ownable_init(owner_);
        if (reporter_ != address(0)) { reporter[reporter_] = true; emit ReporterSet(reporter_, true); }
    }

    function setReporter(address who, bool allowed) external onlyOwner {
        reporter[who] = allowed;
        emit ReporterSet(who, allowed);
    }

    /// Write one verdict. A check older than the one stored is refused (two reporters racing can't roll a token back),
    /// and so is one stamped more than CLOCK_SLACK past the block.
    function post(address token, Verdict calldata v) external {
        if (!reporter[msg.sender]) revert NotReporter();
        _post(token, v);
    }

    function postMany(address[] calldata tokens, Verdict[] calldata vs) external {
        if (!reporter[msg.sender]) revert NotReporter();
        if (tokens.length != vs.length) revert Lengths();
        for (uint256 i; i < tokens.length; ++i) _post(tokens[i], vs[i]);
    }

    function _post(address token, Verdict calldata v) private {
        if (v.verdict > DANGER || v.buyTaxBps > 10_000 || v.sellTaxBps > 10_000 || v.roundTripBps > 10_000) revert BadVerdict();
        Verdict storage s = latest[token];
        if (v.at < s.at || v.at > block.timestamp + CLOCK_SLACK) revert Stale();
        if (s.at == 0) ++checked;
        latest[token] = v;
        emit VerdictPosted(token, v.verdict, v.buyTaxBps, v.sellTaxBps, v.roundTripBps, v.pool, v.reportHash, v.at);
    }

    /// The newest verdict on `token` (all zero = never checked).
    function verdictOf(address token) external view returns (Verdict memory) {
        return latest[token];
    }

    /// True when the newest verdict is DANGER and no older than `maxAge` seconds (0 = any age).
    function isDanger(address token, uint256 maxAge) external view returns (bool) {
        Verdict storage s = latest[token];
        return s.verdict == DANGER && (maxAge == 0 || block.timestamp - s.at <= maxAge);
    }

    /// Several tokens at once, for agents screening a list.
    function verdictsOf(address[] calldata tokens) external view returns (Verdict[] memory out) {
        out = new Verdict[](tokens.length);
        for (uint256 i; i < tokens.length; ++i) out[i] = latest[tokens[i]];
    }
}
