# Integrating AgentBudget

## From Solidity

The hook's constructor takes the chain's v4 `PoolManager`; the contract must sit at an address with the `0x0040` permission bit (see [deploying](deploying.md)). There is no `configure` step.

```solidity
import {AgentBudgetHook} from "agent-budget/src/hooks/AgentBudgetHook.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

PoolKey memory key = PoolKey({
    currency0: currencyA,          // must sort below currency1
    currency1: currencyB,
    fee: 3000,
    tickSpacing: 60,
    hooks: IHooks(address(hook))
});

poolManager.initialize(key, startingSqrtPriceX96);
```

## Identifying the hook from an address

Any caller holding only a hook address can find out what it is, without a registry:

```solidity
IHookMetadata(hookAddress).hookName();   // "AgentBudget"
IHookMetadata(hookAddress).specURI();    // points at hook.json
```

The permission bits are in the address itself: the low fourteen bits of the hook address are the callbacks it implements, so a caller can read them with no call at all.

## Things that will bite you

- **This hook reads `hookData`.** Every swap on the pool must carry the encoded delegation, principal signature, swap authorization and agent signature (see the README), so a router or aggregator that strips it cannot trade the pool.
- **It does not check who submits the swap.** Anyone holding a valid, unspent bundle can use it. Keep bundles private and deadlines short.
- **Deterministic addresses are not deployments.** An address published before a deploy is where the hook *will* be. There is no code at it until the deploy runs.

More at https://agent-budget.pages.dev.
