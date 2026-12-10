// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {AgentBudgetHook} from "src/hooks/AgentBudgetHook.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

/**
 * @notice Plays an agent spending under three delegations from one principal: swaps in both directions, exact input
 * and exact output, sized anywhere up to the cap or aimed exactly at what is left of it. Along the way it replays spent
 * nonces, sends swaps signed by the wrong key, lets one delegation expire, revokes another, and moves time across epoch
 * boundaries. It keeps its own record of each delegation's spend, measured from what every landed swap actually paid.
 *
 * @dev Delegation 0 lives for the whole run, so every run reaches the budget. Delegation 1 expires after a day, and
 * delegation 2 is the only one the handler revokes, so revocation never starves the run of swaps.
 */
contract AgentBudgetHandler is Test {
    uint256 internal constant DELEGATIONS = 3;

    AgentBudgetHook internal immutable hook;
    PoolSwapTest internal immutable swapRouter;
    PoolKey internal key;
    uint256 internal immutable principalKey;
    uint256 internal immutable agentKey;
    uint256 internal constant STRANGER_KEY = 0xBAD;

    AgentBudgetHook.Delegation[DELEGATIONS] internal delegations;

    /// @notice This handler's record of the spend in each delegation's current epoch.
    struct Ledger {
        uint64 epochStart;
        uint256 spent0;
        uint256 spent1;
    }

    mapping(uint256 => Ledger) internal ledger;
    /// @notice The next nonce each delegation has not used yet. Nonces below it all landed.
    mapping(uint256 => uint256) public nextNonce;
    mapping(uint256 => bool) public isRevoked;

    // Violations.
    uint256 public landedOverBudget;
    uint256 public blockedWithinBudget;
    uint256 public landedWithReplayedNonce;
    uint256 public landedWithBadSignature;
    uint256 public landedAfterRevocation;
    uint256 public landedAfterExpiry;
    uint256 public landedWithoutAuthorization;

    // Coverage.
    uint256 public swapsLanded;
    uint256 public budgetRefusals;
    uint256 public epochRollovers;

    constructor(
        AgentBudgetHook hook_,
        PoolSwapTest swapRouter_,
        PoolKey memory key_,
        uint256 principalKey_,
        uint256 agentKey_
    ) {
        hook = hook_;
        swapRouter = swapRouter_;
        key = key_;
        principalKey = principalKey_;
        agentKey = agentKey_;

        address principal = vm.addr(principalKey_);
        address agent = vm.addr(agentKey_);
        PoolId id = key_.toId();
        delegations[0] = AgentBudgetHook.Delegation(
            principal, agent, id, 5e15, 3e15, 1 hours, uint64(block.timestamp + 3650 days), bytes32(uint256(1))
        );
        delegations[1] = AgentBudgetHook.Delegation(
            principal, agent, id, 2e15, 4e15, 10 minutes, uint64(block.timestamp + 1 days), bytes32(uint256(2))
        );
        delegations[2] = AgentBudgetHook.Delegation(
            principal, agent, id, 1e15, 1e15, 1 days, uint64(block.timestamp + 3650 days), bytes32(uint256(3))
        );
        for (uint256 d = 0; d < DELEGATIONS; d++) {
            nextNonce[d] = 1;
        }

        address[2] memory tokens = [Currency.unwrap(key_.currency0), Currency.unwrap(key_.currency1)];
        for (uint256 i = 0; i < 2; i++) {
            MockERC20(tokens[i]).mint(address(this), 1e30);
            MockERC20(tokens[i]).approve(address(swapRouter_), type(uint256).max);
        }
    }

    function delegationOf(uint256 d) external view returns (AgentBudgetHook.Delegation memory) {
        return delegations[d];
    }

    function delegationCount() external pure returns (uint256) {
        return DELEGATIONS;
    }

    /// @notice The handler's record of delegation `d`, as of the epoch it last spent in.
    function ledgerOf(uint256 d) external view returns (uint64 epochStart, uint256 spent0, uint256 spent1) {
        Ledger memory l = ledger[d];
        return (l.epochStart, l.spent0, l.spent1);
    }

    /// @notice The start of the epoch in progress for delegation `d`, worked out independently of the hook.
    function currentEpochStart(uint256 d) public view returns (uint64) {
        uint256 length = delegations[d].epochLength;
        return uint64(block.timestamp - (block.timestamp % length));
    }

    /// @notice What delegation `d` has spent so far in the epoch in progress, by this handler's record.
    function spentThisEpoch(uint256 d) public view returns (uint256 spent0, uint256 spent1) {
        if (ledger[d].epochStart != currentEpochStart(d)) return (0, 0);
        return (ledger[d].spent0, ledger[d].spent1);
    }

    /// @notice A swap of any size up to the larger cap, either direction, exact input or exact output.
    function swap(uint256 delegationSeed, bool zeroForOne, bool exactInput, uint256 amountSeed) external {
        uint256 d = bound(delegationSeed, 0, DELEGATIONS - 1);
        uint256 amount = bound(amountSeed, 1e9, 6e15);
        _authorisedSwap(d, zeroForOne, exactInput, amount);
    }

    /**
     * @notice An exact-input swap for exactly what is left of the budget, or one unit either side, so an off-by-one in
     * the cap check cannot hide between the sizes {swap} happens to pick.
     */
    function swapTheRemainder(uint256 delegationSeed, bool zeroForOne, uint256 offsetSeed) external {
        uint256 d = bound(delegationSeed, 0, DELEGATIONS - 1);
        (uint256 spent0, uint256 spent1) = spentThisEpoch(d);
        uint256 left = zeroForOne ? delegations[d].cap0 - spent0 : delegations[d].cap1 - spent1;
        uint256 amount = left + bound(offsetSeed, 0, 2);
        if (amount < 2) return;
        _authorisedSwap(d, zeroForOne, true, amount - 1);
    }

    /// @notice Re-send a nonce that already landed. It must never land twice.
    function replay(uint256 delegationSeed, uint256 nonceSeed, bool zeroForOne) external {
        uint256 d = bound(delegationSeed, 0, DELEGATIONS - 1);
        if (nextNonce[d] == 1) return;
        uint256 nonce = bound(nonceSeed, 1, nextNonce[d] - 1);
        if (_trySwap(zeroForOne, -int256(1e9), _hookData(d, nonce, agentKey))) landedWithReplayedNonce++;
    }

    /// @notice A swap under a valid delegation but authorised by a key that is not the agent's.
    function strangerSwap(uint256 delegationSeed, bool zeroForOne) external {
        uint256 d = bound(delegationSeed, 0, DELEGATIONS - 1);
        if (_trySwap(zeroForOne, -int256(1e9), _hookData(d, nextNonce[d], STRANGER_KEY))) landedWithBadSignature++;
    }

    /// @notice A swap with no authorisation at all.
    function unauthorisedSwap(bool zeroForOne) external {
        if (_trySwap(zeroForOne, -int256(1e9), "")) landedWithoutAuthorization++;
    }

    function revokeTheThird() external {
        vm.prank(delegations[2].principal);
        hook.revoke(delegations[2]);
        isRevoked[2] = true;
    }

    function warp(uint256 secondsSeed) external {
        vm.warp(block.timestamp + bound(secondsSeed, 1, 3 hours));
    }

    function _authorisedSwap(uint256 d, bool zeroForOne, bool exactInput, uint256 amount) private {
        AgentBudgetHook.Delegation memory delegation = delegations[d];
        bool dead = isRevoked[d] || block.timestamp > delegation.expiry;
        (uint256 spent0, uint256 spent1) = spentThisEpoch(d);
        // An exact-input swap spends exactly `amount` of the input currency, so its verdict is known in advance.
        bool fits = zeroForOne ? spent0 + amount <= delegation.cap0 : spent1 + amount <= delegation.cap1;

        uint256 nonce = nextNonce[d];
        (bool landed, BalanceDelta delta) =
            _swap(zeroForOne, exactInput ? -int256(amount) : int256(amount), _hookData(d, nonce, agentKey));

        if (!landed) {
            if (exactInput && fits && !dead) blockedWithinBudget++;
            else if (!dead) budgetRefusals++;
            return;
        }

        swapsLanded++;
        nextNonce[d] = nonce + 1;
        if (isRevoked[d]) landedAfterRevocation++;
        if (block.timestamp > delegation.expiry) landedAfterExpiry++;

        uint64 epochStart = currentEpochStart(d);
        if (ledger[d].epochStart != epochStart) {
            if (ledger[d].epochStart != 0) epochRollovers++;
            ledger[d] = Ledger(epochStart, 0, 0);
        }
        if (delta.amount0() < 0) ledger[d].spent0 += uint256(-int256(delta.amount0()));
        if (delta.amount1() < 0) ledger[d].spent1 += uint256(-int256(delta.amount1()));
        if (ledger[d].spent0 > delegation.cap0 || ledger[d].spent1 > delegation.cap1) landedOverBudget++;
    }

    function _trySwap(bool zeroForOne, int256 amountSpecified, bytes memory hookData) private returns (bool landed) {
        (landed,) = _swap(zeroForOne, amountSpecified, hookData);
    }

    function _swap(bool zeroForOne, int256 amountSpecified, bytes memory hookData)
        private
        returns (bool, BalanceDelta)
    {
        try swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            hookData
        ) returns (
            BalanceDelta delta
        ) {
            return (true, delta);
        } catch {
            return (false, BalanceDelta.wrap(0));
        }
    }

    function _hookData(uint256 d, uint256 nonce, uint256 signerKey) private view returns (bytes memory) {
        AgentBudgetHook.Delegation memory delegation = delegations[d];
        AgentBudgetHook.SwapAuthorization memory authorization = AgentBudgetHook.SwapAuthorization({
            delegationHash: hook.hashDelegation(delegation), nonce: nonce, deadline: uint64(block.timestamp + 1 hours)
        });
        return abi.encode(
            delegation,
            _sign(principalKey, hook.delegationDigest(delegation)),
            authorization,
            _sign(signerKey, hook.swapDigest(authorization))
        );
    }

    function _sign(uint256 signerKey, bytes32 digest) private pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, digest);
        return abi.encodePacked(r, s, v);
    }
}

contract AgentBudgetHookInvariantTest is ForgeTest {
    AgentBudgetHook internal hook;
    AgentBudgetHandler internal handler;
    PoolKey internal poolKey;

    function setUp() public {
        setUpForge();

        hook = AgentBudgetHook(
            deployHookTo(
                "src/hooks/AgentBudgetHook.sol:AgentBudgetHook", Hooks.AFTER_SWAP_FLAG, abi.encode(address(manager))
            )
        );
        poolKey = PoolKey(currency0, currency1, 3000, 60, IHooks(address(hook)));
        manager.initialize(poolKey, SQRT_PRICE_1_1);
        // Deep enough that no swap in the run reaches the price limit, so an exact-input swap always spends its input.
        modifyLiquidityRouter.modifyLiquidity(poolKey, ModifyLiquidityParams(-887220, 887220, 1e24, 0), ZERO_BYTES);

        // Epoch boundaries are absolute, so start the clock somewhere unaligned.
        vm.warp(1_800_000_123);
        handler = new AgentBudgetHandler(hook, swapRouter, poolKey, 0xA11CE, 0xB0B);
        targetContract(address(handler));
    }

    /// @notice The spend the hook has recorded is exactly what the landed swaps paid, epoch by epoch.
    function invariant_recordedSpendMatchesWhatSwapsPaid() public view {
        for (uint256 d = 0; d < handler.delegationCount(); d++) {
            (uint64 epochStart, uint128 spent0, uint128 spent1) =
                hook.usageOf(hook.hashDelegation(handler.delegationOf(d)));
            (uint64 ghostEpoch, uint256 ghost0, uint256 ghost1) = handler.ledgerOf(d);
            assertEq(epochStart, ghostEpoch, "epoch start");
            assertEq(spent0, ghost0, "currency0 spend");
            assertEq(spent1, ghost1, "currency1 spend");
        }
    }

    /// @notice No delegation's recorded spend is ever above its cap, in either currency.
    function invariant_spendNeverExceedsTheCap() public view {
        for (uint256 d = 0; d < handler.delegationCount(); d++) {
            AgentBudgetHook.Delegation memory delegation = handler.delegationOf(d);
            (, uint128 spent0, uint128 spent1) = hook.usageOf(hook.hashDelegation(delegation));
            assertLe(spent0, delegation.cap0, "currency0 over cap");
            assertLe(spent1, delegation.cap1, "currency1 over cap");
        }
    }

    /// @notice What the hook reports as left this epoch is the cap less what was spent in it, and the full cap once the
    /// epoch has rolled over.
    function invariant_remainingBudgetIsCapLessThisEpochsSpend() public view {
        for (uint256 d = 0; d < handler.delegationCount(); d++) {
            AgentBudgetHook.Delegation memory delegation = handler.delegationOf(d);
            (uint256 remaining0, uint256 remaining1) = hook.remainingBudget(delegation);
            (uint256 spent0, uint256 spent1) = handler.spentThisEpoch(d);
            assertEq(remaining0, delegation.cap0 - spent0, "currency0 remaining");
            assertEq(remaining1, delegation.cap1 - spent1, "currency1 remaining");
        }
    }

    /// @notice Exactly the nonces that landed are spent: a refused swap never burns its nonce.
    function invariant_onlyLandedNoncesAreSpent() public view {
        for (uint256 d = 0; d < handler.delegationCount(); d++) {
            bytes32 delegationHash = hook.hashDelegation(handler.delegationOf(d));
            uint256 next = handler.nextNonce(d);
            for (uint256 n = 1; n < next; n++) {
                assertTrue(hook.nonceUsed(delegationHash, n), "a landed nonce is not marked spent");
            }
            assertFalse(hook.nonceUsed(delegationHash, next), "a nonce was spent by a swap that did not land");
        }
    }

    /// @notice Revocation is permanent and touches only the delegation it names.
    function invariant_onlyTheRevokedDelegationIsRevoked() public view {
        for (uint256 d = 0; d < handler.delegationCount(); d++) {
            assertEq(hook.revoked(hook.hashDelegation(handler.delegationOf(d))), handler.isRevoked(d), "revocation");
        }
    }

    /// @notice Every swap got the verdict the budget, nonces, signatures, expiry and revocation imply.
    function invariant_noSwapGotTheWrongVerdict() public view {
        assertEq(handler.landedOverBudget(), 0, "a swap took a delegation over its cap");
        assertEq(handler.blockedWithinBudget(), 0, "a swap that fit the budget was refused");
        assertEq(handler.landedWithReplayedNonce(), 0, "a nonce landed twice");
        assertEq(handler.landedWithBadSignature(), 0, "a swap the agent did not sign landed");
        assertEq(handler.landedAfterRevocation(), 0, "a revoked delegation still spent");
        assertEq(handler.landedAfterExpiry(), 0, "an expired delegation still spent");
        assertEq(handler.landedWithoutAuthorization(), 0, "a swap without authorisation landed");
    }

    /// @notice Swaps landed and the budget refused some, so the verdict checks are not vacuous.
    function afterInvariant() public view {
        assertGt(handler.swapsLanded(), 0, "no swap ever landed");
        assertGt(handler.budgetRefusals(), 0, "the budget never refused a swap");
    }
}
