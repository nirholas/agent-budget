# AgentBudget

AgentBudget is a Uniswap v4 hook that makes a pool enforce a spending limit for autonomous agents: an agent may swap only under a budget its principal signed, and the pool reverts any swap that would take it past the cap. It is unaudited and needs no smart account.

- **Site:** https://agent-budget.pages.dev
- **Catalogue:** https://hookforge.pages.dev
- **Contract:** [`src/hooks/AgentBudgetHook.sol`](src/hooks/AgentBudgetHook.sol)
- **Licence:** Apache-2.0

## What it does

| | |
| --- | --- |
| Callbacks | `afterSwap` only (1 of 14, address mask `0x0040`) |
| Fee | Not touched. The pool uses an ordinary static fee |
| Gate | Every swap on the pool must carry `hookData`. A swap without it reverts with `AuthorizationRequired` |
| What is signed | The principal signs an EIP-712 `Delegation` (agent, pool id, per-epoch caps in currency0 and currency1, epoch length, expiry, salt). The agent signs a `SwapAuthorization` (delegation hash, nonce, deadline) for each swap. Both signatures accept ERC-1271 contract accounts |
| What is metered | Tokens paid by the swapper, read from the `afterSwap` balance delta (negative amounts only), per delegation per epoch. Epochs are aligned to absolute time (`timestamp / epochLength`) and do not roll over |
| Where funds sit | Nowhere in the hook. It moves no tokens, takes no balance delta and grants no allowance |
| Admin | None. No owner, no pause, no upgrade path. A principal can revoke their own delegation, permanently |
| Constructor | `AgentBudgetHook(IPoolManager poolManager)`. The EIP-712 domain is name `HookForgeAgentBudget`, version `1` |
| Per-pool config | None. Limits live in each delegation, not in the hook |

## How it works

Giving an autonomous agent a key forces a choice between two bad options: a small approval that stalls the agent when it needs more, or an unbounded approval where only the agent's own code stands between a bug and the whole balance. Smart-account policy engines solve this at the cost of a smart account. This hook puts the limit in the pool, so it applies to any wallet, router or account type that trades there.

A principal signs one `Delegation` off-chain. The agent signs each swap it makes under it, and the pair of signatures plus the delegation travel in the swap's `hookData`. In `afterSwap` the hook checks the pool id, the expiries, revocation, both signatures and the nonce, then adds the tokens the swap actually cost to the epoch's running total and reverts if either currency passes its cap. A revert in `afterSwap` unwinds the whole swap, so an over-budget trade never lands.

It measures in `afterSwap` on purpose. Before the swap the only figure is `amountSpecified`, which on an exact-output swap says nothing about what the swapper will pay, so a cap checked there could be evaded by asking for an exact output. After the swap the true spend is in the delta.

Read `remainingBudget(delegation)` for what is left this epoch, and `usageOf`, `nonceUsed` and `revoked` for the stored state. The hook emits `BudgetSpent` on every swap that clears and `DelegationRevoked` on revocation.

## What it does not do

- **It limits a venue, not a key.** The agent still needs its own ERC-20 approval to trade, and an agent with an unbounded approval can spend the same funds on any venue that does not enforce a delegation. This raises the cost of a compromised agent; it does not bound it absolutely.
- **It does not check who calls.** `afterSwap` ignores the `sender` argument and the agent's signature covers only the delegation hash, a nonce and a deadline, not the swap's direction or size. Anyone holding a valid, unspent `hookData` bundle can submit a swap with it before the agent does, so keep bundles private and use short deadlines.
- **It locks the pool to delegated swaps.** Every swap on the pool needs `hookData`, so an aggregator or router that strips it cannot trade the pool. Liquidity changes are not gated.
- **It counts gross spend.** Tokens received are not netted against tokens paid.

## Prior art

Per-agent policy engines exist in smart-account land (session keys, ERC-7710 delegations, module-based spending limits), and hooks that gate swaps on an allowlist or a credential are common. Enforcing a signed, per-epoch, per-currency spending cap inside the AMM, on behalf of an EOA principal with no smart account anywhere in the path, is the contribution here.

## Using it

Deploy the hook with the chain's v4 `PoolManager` as its only constructor argument (see [Deploy](#deploy); the address needs the `0x0040` bits, so the deploy script mines a CREATE2 salt). There is no `configure` step: initialize an ordinary pool with the hook address and swaps are gated from the first one.

```solidity
poolManager.initialize(key, startingSqrtPriceX96);
```

Each swap carries this `hookData`:

```solidity
AgentBudgetHook.Delegation memory d = AgentBudgetHook.Delegation({
    principal: principal, agent: agent, poolId: key.toId(),
    cap0: 1e18, cap1: 3000e6,        // most the agent may spend per epoch in each currency
    epochLength: 1 days, expiry: uint64(block.timestamp + 30 days),
    salt: bytes32(uint256(1))
});
bytes memory principalSig = sign(principalKey, hook.delegationDigest(d));

AgentBudgetHook.SwapAuthorization memory a = AgentBudgetHook.SwapAuthorization({
    delegationHash: hook.hashDelegation(d), nonce: 1, deadline: uint64(block.timestamp + 1 hours)
});
bytes memory agentSig = sign(agentKey, hook.swapDigest(a));

bytes memory hookData = abi.encode(d, principalSig, a, agentSig);
```

Revoke with `hook.revoke(d)`, callable only by `d.principal`. To start over, sign a new delegation with a different `salt`.

## FAQ

### What is AgentBudget?

A Uniswap v4 hook that gates a pool behind signed spending budgets. A principal delegates to an agent address with per-epoch caps in each of the pool's two currencies, and the pool reverts swaps that would exceed them.

### How is it different from a smart-account spending limit or session key?

The limit is enforced by the pool, not by the spender's account, so the principal can be a plain EOA and the agent can use any router. The trade-off is scope: it limits this venue only.

### Does it hold funds or approve tokens?

No. It never custodies funds, moves a token or grants an allowance. The agent still needs its own token approval to trade.

### How is spending measured?

In `afterSwap`, from the balance delta: the amounts the swapper paid, summed per delegation for the current epoch and compared with `cap0` and `cap1`. Exact-output swaps are metered on what they actually cost. Budgets reset on the epoch boundary and do not roll over.

### Who can revoke a delegation, and can it be undone?

Only the delegation's principal, with `revoke`. It is permanent. To resume, sign a new delegation with a different `salt`.

### Can I replay a signed swap?

Not with the same nonce: each `(delegation, nonce)` pair is single use, and the swap signature has a deadline.

### Is there an owner or a pause switch?

No. The contract has no owner, no pause and no upgrade path.

### Which chains does it work on?

Any chain with a Uniswap v4 `PoolManager`. [`src/libraries/Chains.sol`](src/libraries/Chains.sol) lists the `PoolManager` for 18 chains and the deploy script picks it from `block.chainid`. The `deterministic` addresses in [`hook.json`](hook.json) are mined CREATE2 results with no code at them: nothing here is deployed.

### Is it audited?

No third party has reviewed it. It is built on OpenZeppelin's `BaseHook` and tested against a real `PoolManager` (unit tests for budgets, epochs, revocation, replay and forged caps, a fuzz test, and a stateful invariant suite in `test/AgentBudgetHook.invariant.t.sol` that checks recorded spend against what every landed swap paid, across epochs, replays, forged signatures, expiry and revocation), which is not an audit.

## What it reverts with

| Error | Meaning |
| --- | --- |
| `AuthorizationRequired()` | The swap carried no `hookData`, so there was no delegation to check it against. |
| `BadAgentSignature()` | The swap signature does not recover to the delegation's agent. |
| `BadPrincipalSignature()` | The delegation signature does not recover to the named principal. |
| `BudgetExceeded(uint8,uint128,uint256)` | The swap would take the agent past its budget for the epoch in progress. |
| `Expired()` | The delegation has expired, or the swap authorisation has. |
| `InvalidEpochLength()` | `epochLength` of zero would make every swap its own epoch, which is no budget at all. |
| `NonceAlreadyUsed(uint256)` | This nonce has already been spent under this delegation. |
| `Revoked()` | The principal has revoked this delegation. |
| `WrongPool()` | The delegation is for a different pool than the one being swapped. |

## The callbacks it claims

Uniswap v4 reads a hook's permissions from the low fourteen bits of its own address, which is why deploying one means mining a CREATE2 salt. This hook claims 1 of the fourteen:

- `afterSwap`

Mask: `0x40`, so every deployment of this hook has an address ending in those bits.

## It says what it is, on-chain

Every hook in this family implements `IHookMetadata`: four view functions that let an indexer, a wallet, a router or an agent identify a hook from its address alone, with no registry in the loop.

```bash
cast call $HOOK "hookName()(string)"    # AgentBudget
cast call $HOOK "hookVersion()(string)" # 1.0.0
cast call $HOOK "specURI()(string)"     # the machine-readable manifest
cast call $HOOK "hookTags()(string[])"  # agent, delegation, spending-limit, eip712, no-admin
```

The manifest this repository ships as [`hook.json`](hook.json) is what `specURI()` points at.

## Build and test

```bash
git clone --recurse-submodules https://github.com/nirholas/agent-budget
cd agent-budget
forge build
forge test
```

Foundry 1.7 or newer, Solidity 0.8.26, EVM version `cancun` (Uniswap v4 requires transient storage).

## Deploy

```bash
# Dry run: mines the salt and prints the address without sending anything.
forge script script/Deploy.s.sol --rpc-url $RPC_URL

# For real.
forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --verify
```

Needs a funded deployer on the target chain: `PRIVATE_KEY` in the environment, or `--account` / `--ledger`. See [`docs/deploying.md`](docs/deploying.md).

## Status

**Unaudited.** Built on OpenZeppelin's hook bases and tested against a real `PoolManager`. No third party has reviewed this code. Read "what it does not do" above before putting money behind it.

Not affiliated with Uniswap Labs.

<!-- three.ws:growth -->
## Built for AI agents too

Coding agents and LLM tooling can read this repo directly: [AGENTS.md](./AGENTS.md), [llms.txt](./llms.txt), [llms-full.txt](./llms-full.txt). Point an agent at `https://github.com/nirholas/agent-budget` and it has the context it needs.

## More from the same author

- [All repositories by nirholas](https://github.com/nirholas/nirholas#readme): the full catalog, grouped by topic
- [three.ws](https://three.ws): the platform for 3D AI agents with Solana wallets, a skill marketplace and x402 payments
- Questions or ideas: [open an issue](https://github.com/nirholas/agent-budget/issues) or [start a discussion](https://github.com/nirholas/agent-budget/discussions)

<!-- /three.ws:growth -->

<!-- nirholas:watermark -->

---

<p align="center">
  Built by <a href="https://github.com/nirholas"><b>nirholas</b></a> · <a href="https://x.com/nichxbt">@nichxbt</a> · <a href="https://github.com/nirholas">github.com/nirholas</a>
</p>

<!-- /nirholas:watermark -->
