# AGENTS.md

Notes for AI coding agents working in this repository. Everything here comes from the files in the tree.

## What this repository is

AgentBudget is a Uniswap v4 hook (Solidity 0.8.26, Foundry, EVM `cancun`). It claims only `afterSwap` (address mask `0x0040`), gates every swap on signed EIP-712 delegations carried in `hookData`, meters what the swapper paid per delegation per epoch, and reverts over-budget swaps. It has no owner and holds no funds. It is unaudited.

## Layout

- `src/hooks/AgentBudgetHook.sol`: the hook. The NatSpec holds the summary, prior art and limitation that feed `hook.json` and the site.
- `src/base/`: `ForgeHook` (OpenZeppelin `BaseHook` plus metadata) and `ForgeMetadata` (`hookName`, `hookVersion`, `specURI`, `hookTags`).
- `src/libraries/Chains.sol`: v4 `PoolManager` address per chain id.
- `test/AgentBudgetHook.t.sol`: unit and fuzz tests against a real `PoolManager`. `test/utils/ForgeTest.sol` is the shared harness.
- `test/AgentBudgetHook.invariant.t.sol`: stateful invariant suite. Three delegations, swaps in both directions (exact in and out), replays, forged signatures, expiry, revocation and epoch rollovers; checks recorded spend against what swaps actually paid, the caps, `remainingBudget`, nonces and every verdict.
- `script/Deploy.s.sol`: mines a CREATE2 salt and deploys.
- `hook.json`: generated manifest (permissions, errors, deployments). `specURI()` points at its published copy.
- `web/`: static site. `web/src/index.html` is the source, `web/build.mjs` writes `web/dist` (gitignored).
- `docs/`: `deploying.md`, `integrating.md`. `lib/`: git submodules.

## Commands

```bash
git clone --recurse-submodules https://github.com/nirholas/agent-budget
forge build
forge test            # 14 tests (fuzz runs 512) plus the 6-invariant stateful suite
node web/build.mjs    # builds web/dist, no npm install needed
```

There is no npm install step: `package.json` only names scripts that call `forge` and `node`.

## Rules

- A change to a permission flag changes the required address bits (`0x0040`). Update `Deploy.s.sol` `FLAGS`, the test's `deployHookTo` flags, `hook.json` and the README together.
- Delegation and swap-authorization typehashes, the EIP-712 domain (`HookForgeAgentBudget`, `1`) and `hashDelegation` must stay in sync with what signers produce. Changing any of them invalidates every signed delegation.
- The hook ignores `sender`, so do not describe it as binding the swap to the agent's address. It checks two signatures, a nonce and a deadline.
- Do not describe the hook as deployed, audited or production-ready. The addresses in `hook.json` marked `deterministic` have no code at them.
- Never commit `.env` or a private key. `PRIVATE_KEY` and `RPC_URL` come from the environment.
- Do not add GitHub Actions workflows.
- Commit messages follow `type(scope): what changed and why`.

## Where to raise things

- Bugs and ideas: https://github.com/nirholas/agent-budget/issues
- Security issues: https://github.com/nirholas/agent-budget/security/advisories/new, never a public issue.
