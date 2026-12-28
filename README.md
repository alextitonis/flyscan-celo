# Fly Scan on Celo

Can a fresh holder sell this token, and what does the token take on the way? Fly Scan answers that for Celo tokens and
writes the answer on chain, where any agent, wallet or contract can read it for free before it buys.

- **`src/SellProbe.sol`** buys a token through its own pool and sells everything back, inside one `eth_call`. It is never
  deployed: a state override puts its code and a small balance at an unused address. Nothing is sent or spent. It covers
  Uniswap v2 style pairs, Velodrome style pairs and Uniswap v3 style pools, and reports the step that failed with the
  token's own revert reason.
- **`src/FlyScanVerdicts.sol`** is the registry. Each verdict holds the buy tax, the sell tax, the round-trip loss, the
  pool, the time of the check and the hash of the full report.
- **`python/celoprobe.py`** finds a token's pools and runs the probe.
- **`python/read_verdict.py`** reads a verdict and checks the full report against its on-chain hash.

## Registry

Celo mainnet: [`0xf0b95D90e09F5967831338CF7cdE019C7ab02b8b`](https://celoscan.io/address/0xf0b95D90e09F5967831338CF7cdE019C7ab02b8b)

## Use it from a contract

```solidity
interface IFlyScan { function isDanger(address token, uint256 maxAge) external view returns (bool); }

require(!IFlyScan(REGISTRY).isDanger(token, 7 days), "Fly Scan: can't be sold");
```

`isDanger` is false for a token that was never checked. Read `verdictOf(token)` when unknown should count as a no.
Verdicts: 0 unknown, 1 clear, 2 caution, 3 danger.

## Check a token yourself

```sh
pip install -r python/requirements.txt
cd python && python -c "import celoprobe, json; print(json.dumps(celoprobe.probe('0x71e26d0E519D14591b9dE9a0fE9513A398101490'), indent=2))"
```

## Tests

```sh
npm install
forge test                       # the fork tests use https://forno.celo.org, or CELO_RPC
```

## Limits

- A clear verdict is what the checks saw at that moment, not a guarantee. A contract can change after it.
- Uniswap v4 pools are not covered yet.
- A token that blocks every contract would be flagged, because the probe is a contract.
- The owner of the registry chooses who can post, and can upgrade it.
- The code has tests. It has not been audited.

The hosted service that posts the verdicts is run by [fly.ai](https://www.flyaiworld.com/scan) and is not in this repo.

MIT license.
