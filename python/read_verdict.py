"""Read Fly Scan's verdict on a Celo token from the chain, and check the full report against its on-chain hash.

    python read_verdict.py 0x71e26d0E519D14591b9dE9a0fE9513A398101490
"""
from __future__ import annotations

import json
import os
import sys

import requests
from eth_abi import decode, encode
from eth_utils import keccak

import celoprobe

API = "https://flyai-x402.fly.dev/celo/{token}"
REGISTRY = "0xf0b95D90e09F5967831338CF7cdE019C7ab02b8b"
VERDICT = "(uint8,uint16,uint16,uint16,uint40,address,bytes32)"
NAMES = ["unknown", "clear", "caution", "danger"]


def verdict_of(registry: str, token: str) -> dict:
    data = keccak(text="verdictOf(address)")[:4] + encode(["address"], [token])
    raw = celoprobe.rpc("eth_call", [{"to": registry, "data": "0x" + data.hex()}, "latest"])
    v, = decode([VERDICT], bytes.fromhex(raw[2:]))
    return {"verdict": NAMES[v[0]], "buy_tax_bps": v[1], "sell_tax_bps": v[2], "round_trip_bps": v[3], "at": v[4],
            "pool": v[5], "report_hash": "0x" + v[6].hex()}


def report_hash(report: dict) -> str:
    """keccak256 of the report's canonical JSON: sorted keys, no spaces, UTF-8."""
    return "0x" + keccak(json.dumps(report, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()).hex()


if __name__ == "__main__":
    registry, token = os.environ.get("FLYSCAN_REGISTRY", REGISTRY), sys.argv[1]
    v = verdict_of(registry, token)
    print(json.dumps(v, indent=2))
    if v["verdict"] != "unknown" or v["at"]:
        r = requests.get(API.format(token=token), timeout=20)
        if r.ok:
            print("report matches the chain:", report_hash(r.json()["report"]) == v["report_hash"])
