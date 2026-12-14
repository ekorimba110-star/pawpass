# PawPass

PawPass is an open-source, Agent ID–gated NFT membership pass built with
Foundry and OpenZeppelin. It pairs two ERC-721 contracts:

- **Paw Pass** (`src/PawPass.sol`) — max supply 10,000. One free mint per
  wallet that holds a Space ID Agent ID. Paid mints unlock ten sequential
  tiers (Bronze → Obsidian) and require a Paw Key with remaining charges.
  Two same-tier Passes can be merged (burned) into one Pass of the next
  tier. Metadata and artwork are generated fully on-chain as SVG.
- **Paw Key** (`src/PawKey.sol`) — max supply 1,000, 10 charges per Key.
  Charges live on the token, so a transferred Key carries its remaining
  charges. Only the Paw Pass contract can consume charges.

Every mint path is open, priced, and enforced on-chain. There is no hidden
mint path and no admin mint.

## Status

**Testnet only. Audit Pending.**

- v4 is deployed and exercised end-to-end on BSC testnet (chain 97).
- 49/49 Foundry tests pass (`forge test`).
- Mainnet is **not** live. A mainnet deploy will only happen after an
  independent re-audit of the deployed addresses returns a clear result:
  deploy → audit → only then any liquidity. Until then the audit status is
  **Audit Pending** — this code has not been certified by an external
  auditor.

### Testnet deployment (BSC testnet, chain 97)

| Contract | Address |
|---|---|
| PawPass v4 | `0x92c8B0f77d37ed7eb669AF807DBaAD127eac3cba` |
| PawKey v4 | `0xAFb0c949de9a934C275402fcC379bc1b767B9390` |
| MockAgentIdRegistry v4 (test-only) | `0x43F943814c7a86c551151aa35E9fA7A6FC2EE2dc` |

`src/MockAgentIdRegistry.sol` is a test-only stand-in for the Space ID
Agent ID registry. It reverts on mainnet (chain 56) by construction and
must never be used in production.

## How it works

1. **Free mint** — a wallet holding an Agent ID mints one STANDARD-tier
   Pass for free (`mintFree`). One per wallet, enforced on-chain.
2. **Buy a Paw Key** — Agent ID holders buy a Key (0.002 BNB) with 10
   charges.
3. **Paid mints** — each paid mint consumes one Key charge and mints the
   next tier in sequence; tiers cannot be skipped or chosen. Tier prices
   run from 0.001 BNB (Bronze, Silver, Gold) up to 0.008 BNB (Obsidian).
   Bulk minting 1–10 Passes in one transaction is supported
   (bulk 10 = 0.031 BNB).
4. **Merge** — burn two same-tier Passes plus a 0.001 BNB fee to receive
   one Pass of the next tier. Obsidian (top tier) cannot merge. Merging
   consumes no Key charges.
5. **Royalties** — ERC-2981, 5% to the contract owner. Owner-only
   withdraw and emergency pause (`Ownable2Step` + `Pausable`).

Serial numbers are printed on the on-chain SVG art and in the metadata
(`#ID`, `No. ID / 10000`).

## Build & test

Requires [Foundry](https://book.getfoundry.sh/getting-started/installation).

```bash
git clone https://github.com/ekorimba110-star/pawpass.git
cd pawpass
forge install   # OpenZeppelin Contracts + forge-std (git submodules)
forge build
forge test      # 49 tests: pricing, merge, serials, access control, reverts
```

## Deploy (testnet)

```bash
PRIVATE_KEY=<your-testnet-key> forge script script/Deploy.s.sol \
  --rpc-url https://bsc-testnet.publicnode.com --broadcast
```

`script/DeployMainnet.s.sol` exists for the future mainnet launch. It
enforces chain 56, the real Space ID Agent ID registry, deployer == owner,
and a separate social verifier address. It has not been run.

Never commit private keys. Pass keys via environment variables only;
`.env` and `.testnet-key` are git-ignored.

## Roadmap

- [x] v4 contracts + 49-test Foundry suite
- [x] BSC testnet deployment + end-to-end mint site verification
- [ ] Independent security audit of the deployed contracts (Audit Pending)
- [ ] Mainnet deployment (only after a clear audit)
- [ ] Token-per-Pass redemption at TGE (holder pool / total Pass minted;
      Passes returned to the team on redemption, not burned)

## License

MIT — see [LICENSE](LICENSE).
