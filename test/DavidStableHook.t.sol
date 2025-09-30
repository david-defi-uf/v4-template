// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";

/* v4 core / periphery */
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath as V4TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IPoolManager, SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";

/* OZ ERC20 */
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/* Local contracts */
import {Deployers} from "./utils/Deployers.sol";
import {EasyPosm} from "./utils/libraries/EasyPosm.sol";
import {DavidStableHook} from "../src/DavidStableHook.sol";
import {ILendingAdapter} from "../src/Interfaces/ILendingAdapter.sol";
import {IUniswapV3PoolLike} from "../src/Interfaces/IUniswapV3PoolLike.sol";

/* -------------------------------------------------------
 *   Simple 6-dec ERC20 mocks for USDC / USDT (and 18d WETH)
 * ----------------------------------------------------- */
contract ERC20MockDecimals is ERC20 {
    uint8 private immutable _dec;

    constructor(string memory n, string memory s, uint8 d) ERC20(n, s) {
        _dec = d;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/* -------------------------------------------------------
 *   Minimal Lending Adapter Mock
 * ----------------------------------------------------- */
contract MockLending is ILendingAdapter {
    // balances[holder][token] (holder is the hook contract)
    mapping(address => mapping(address => uint256)) public balances;

    function deposit(address token, uint256 amount) external {
        if (amount == 0) return;
        IERC20(token).transferFrom(msg.sender, address(this), amount);
        balances[msg.sender][token] += amount;
    }

    function withdraw(address token, uint256 amount) external returns (uint256 withdrawn) {
        if (amount == 0) return 0;
        uint256 avail = balances[msg.sender][token];
        uint256 toSend = amount > avail ? avail : amount;
        if (toSend > 0) {
            balances[msg.sender][token] = avail - toSend;
            IERC20(token).transfer(msg.sender, toSend);
        }
        return toSend;
    }

    function balance(address token, address holder) external view returns (uint256) {
        return balances[holder][token];
    }
}

/* -------------------------------------------------------
 *   Uniswap V3 Pool Mock (constant mean tick TWAP)
 *   - observe([secondsAgo, 0]) returns cumulative ticks:
 *     tickCum(secondsAgo) = -tick * secondsAgo, tickCum(0) = 0
 *     => meanTick = tick
 * ----------------------------------------------------- */
contract MockV3Pool is IUniswapV3PoolLike {
    address public immutable _token0;
    address public immutable _token1;
    uint24 public immutable _fee;
    int24 public mockTick; // default 0 → price ~ 1.0

    constructor(address t0, address t1, uint24 poolFee) {
        _token0 = t0;
        _token1 = t1;
        _fee = poolFee;
    }

    function setMockTick(int24 t) external {
        mockTick = t;
    }

    function token0() external view returns (address) {
        return _token0;
    }

    function token1() external view returns (address) {
        return _token1;
    }

    function fee() external view returns (uint24) {
        return _fee;
    }

    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128)
    {
        uint256 n = secondsAgos.length;
        tickCumulatives = new int56[](n);
        secondsPerLiquidityCumulativeX128 = new uint160[](n);
        for (uint256 i = 0; i < n; i++) {
            uint32 s = secondsAgos[i];
            tickCumulatives[i] = int56(-int256(mockTick) * int256(uint256(s)));
            secondsPerLiquidityCumulativeX128[i] = 0;
        }
    }
}

/* -------------------------------------------------------
 *                      TESTS
 * ----------------------------------------------------- */
contract DavidStableHookTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;
    using EasyPosm for IPositionManager;

    // Tokens (addresses & Currency wrappers)
    ERC20MockDecimals internal usdcToken;
    ERC20MockDecimals internal usdtToken;
    ERC20MockDecimals internal wethToken;
    Currency USDC;
    Currency USDT;
    Currency WETH;

    // Stable pool (USDC/USDT) with the hook
    PoolKey stableKey;
    PoolId stableId;
    bool internal usdcIs0; // true if USDC is currency0, false if USDT is currency0

    // V3 oracles
    MockV3Pool v3EthUsdc;
    MockV3Pool v3EthUsdt;

    // System under test
    DavidStableHook hook;
    MockLending lending;

    address alice = address(0xA11CE);
    address bob = address(0xB0B);

    function setUp() public {
        /* ---------- v4 infra ---------- */
        deployArtifacts(); // sets: poolManager, positionManager, etc.

        /* ---------- tokens (USDC/USDT 6d, WETH 18d) ---------- */
        usdcToken = new ERC20MockDecimals("USD Coin", "USDC", 6);
        usdtToken = new ERC20MockDecimals("Tether USD", "USDT", 6);
        wethToken = new ERC20MockDecimals("Wrapped Ether", "WETH", 18);

        USDC = Currency.wrap(address(usdcToken));
        USDT = Currency.wrap(address(usdtToken));
        WETH = Currency.wrap(address(wethToken));

        /* ---------- fund & approve ---------- */
        _mintAndApprove(USDC, address(this), 10_000_000e6); // 10,000 USDC (6d)
        _mintAndApprove(USDT, address(this), 10_000_000e6);
        _mintAndApprove(WETH, address(this), 10_000e18);

        _mintAndApprove(USDC, alice, 5_000_000e6);
        _mintAndApprove(USDT, alice, 5_000_000e6);
        _mintAndApprove(USDC, bob, 5_000_000e6);
        _mintAndApprove(USDT, bob, 5_000_000e6);

        /* ---------- V3 oracle mocks ---------- */
        v3EthUsdc = new MockV3Pool(address(wethToken), address(usdcToken), 500);
        v3EthUsdt = new MockV3Pool(address(wethToken), address(usdtToken), 500);
        // default mockTick = 0 on both → USDC/USDT ≈ 1.0

        /* ---------- Lending ---------- */
        lending = new MockLending();

        /* ---------- Deploy hook at a valid hook address ---------- */
        uint160 flagsBits =
            Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG;

        address hookAddress = address(uint160(flagsBits) ^ (uint160(0x4444) << 144));

        bytes memory ctor = abi.encode(
            IERC20(address(usdcToken)), // _usdc (6d)
            IERC20(address(usdtToken)), // _usdt (6d)
            poolManager, // _poolManager (v4)
            address(wethToken), // _weth (18d)
            address(v3EthUsdc), // _v3EthUsdc
            address(v3EthUsdt), // _v3EthUsdt
            uint32(300), // _twapSeconds
            ILendingAdapter(address(lending)), // _lending
            address(this) // _owner
        );

        deployCodeTo("DavidStableHook.sol:DavidStableHook", ctor, hookAddress);
        hook = DavidStableHook(hookAddress);

        /* ---------- Create stable pool (USDC/USDT) with hook ---------- */
        // Sort by address as required by v4: currency0 < currency1
        usdcIs0 = uint160(Currency.unwrap(USDC)) < uint160(Currency.unwrap(USDT));

        stableKey = PoolKey({
            currency0: usdcIs0 ? USDC : USDT,
            currency1: usdcIs0 ? USDT : USDC,
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(hook)
        });
        stableId = stableKey.toId();
        poolManager.initialize(stableKey, Constants.SQRT_PRICE_1_1);

        // For baseline tests we want deposits to stay on the hook (no lending)
        hook.setRehypothecation(0);
    }

    /* --------------------------
       Helpers
    -------------------------- */
    function _mintAndApprove(Currency c, address to, uint256 amt) internal {
        address token = Currency.unwrap(c);
        deal(token, to, amt, true);
        vm.startPrank(to);
        IERC20(token).approve(address(positionManager), type(uint256).max);
        IERC20(token).approve(address(poolManager), type(uint256).max);
        vm.stopPrank();
    }

    // Decode helpers for BeforeSwapDelta (assumes underlying is int256: [hi128=a0 | lo128=a1])
    function _deltaAmount0(BeforeSwapDelta d) internal pure returns (int256) {
        int256 w = BeforeSwapDelta.unwrap(d);
        return int256(int128(w >> 128));
    }

    function _deltaAmount1(BeforeSwapDelta d) internal pure returns (int256) {
        int256 w = BeforeSwapDelta.unwrap(d);
        return int256(int128(w));
    }

    /* --------------------------
       Tests: Hook permissions / blocking LP
    -------------------------- */

function test_BlocksNativeAdds_viaBeforeAddLiquidity() public {
    vm.expectRevert(DavidStableHook.AddLiquidityNotAllowed.selector);
    vm.prank(address(poolManager));
    hook.beforeAddLiquidity(
        address(this),
        stableKey,
        ModifyLiquidityParams({
            tickLower: 0,
            tickUpper: 0,
            liquidityDelta: 0,
            salt: bytes32(0)
        }),
        ""
    );
}

    /* --------------------------
       Tests: Deposits / Shares
    -------------------------- */

    function test_DepositMintShares_USDC() public {
        address usdcAddr = Currency.unwrap(USDC);
        uint256 startBal = IERC20(usdcAddr).balanceOf(address(this));
        uint256 amount = 1_000_000; // 1,000 USDC (6d)

        IERC20(usdcAddr).approve(address(hook), amount);
        hook.depositUSDC(amount);

        assertEq(hook.totalUsdcShares(), amount, "totalUsdcShares");
        assertEq(hook.usdcShares(address(this)), amount, "my usdcShares");
        assertEq(IERC20(usdcAddr).balanceOf(address(this)), startBal - amount, "debited");
        assertEq(IERC20(usdcAddr).balanceOf(address(hook)), amount, "hook holds usdc");
    }

    function test_DepositMintShares_USDT() public {
        address usdtAddr = Currency.unwrap(USDT);
        uint256 amount = 2_000_000; // 2,000 USDT (6d)

        IERC20(usdtAddr).approve(address(hook), amount);
        hook.depositUSDT(amount);

        assertEq(hook.totalUsdtShares(), amount, "totalUsdtShares");
        assertEq(hook.usdtShares(address(this)), amount, "my usdtShares");
        assertEq(IERC20(usdtAddr).balanceOf(address(hook)), amount, "hook holds usdt");
    }

    function test_Withdraw_USDC() public {
        address usdcAddr = Currency.unwrap(USDC);
        uint256 amount = 1_500_000; // 1,500

        IERC20(usdcAddr).approve(address(hook), amount);
        hook.depositUSDC(amount);

        uint256 halfShares = amount / 2; // 750
        uint256 balBefore = IERC20(usdcAddr).balanceOf(address(this));
        uint256 paid = hook.withdrawUSDC(halfShares);

        assertEq(paid, amount / 2, "paid should match pro-rata");
        assertEq(IERC20(usdcAddr).balanceOf(address(this)), balBefore + paid, "wallet credited");
        assertEq(hook.totalUsdcShares(), amount - halfShares, "shares reduced");
        assertEq(hook.usdcShares(address(this)), amount - halfShares, "my shares reduced");
    }

    function test_Withdraw_USDT() public {
        address usdtAddr = Currency.unwrap(USDT);
        uint256 amount = 2_400_000; // 2,400

        IERC20(usdtAddr).approve(address(hook), amount);
        hook.depositUSDT(amount);

        uint256 third = amount / 3; // 800
        uint256 balBefore = IERC20(usdtAddr).balanceOf(address(this));
        uint256 paid = hook.withdrawUSDT(third);

        assertEq(paid, third, "paid == pro-rata");
        assertEq(IERC20(usdtAddr).balanceOf(address(this)), balBefore + paid, "wallet credited");
        assertEq(hook.totalUsdtShares(), amount - third, "shares reduced");
        assertEq(hook.usdtShares(address(this)), amount - third, "my shares reduced");
    }

    /* --------------------------
       Tests: Deposit windows (gating)
    -------------------------- */

    function test_DepositWindows_DefaultOpen() public {
        address usdcAddr = Currency.unwrap(USDC);
        address usdtAddr = Currency.unwrap(USDT);
        uint256 amt = 500_000;

        IERC20(usdcAddr).approve(address(hook), amt);
        hook.depositUSDC(amt);
        assertEq(hook.totalUsdcShares(), amt, "USDC shares minted");

        IERC20(usdtAddr).approve(address(hook), amt);
        hook.depositUSDT(amt);
        assertEq(hook.totalUsdtShares(), amt, "USDT shares minted");
    }

    function test_DepositWindows_CloseAndReopen_USDT() public {
        // band=50bps, hyst=15bps by default
        // Make P=USDC/USDT ≈ 1.0050 by setting ETH/USDT tick ~ +50 and ETH/USDC tick = 0
        v3EthUsdc.setMockTick(0);
        v3EthUsdt.setMockTick(50); // approx +0.5%

        // USDT deposits should close (price > upperClose)
        address usdtAddr = Currency.unwrap(USDT);
        IERC20(usdtAddr).approve(address(hook), 1);
        vm.expectRevert(DavidStableHook.USDTDepositClosed.selector);
        hook.depositUSDT(1);

        // Now relax to +35 ticks (~+0.35%), which is ≤ upperReopen (band-hyst = 35bps)
        v3EthUsdt.setMockTick(35);
        // Should re-open and succeed
        hook.depositUSDT(1);
    }

    /* --------------------------
       Tests: beforeSwap pricing (exact-in & exact-out)
    -------------------------- */

    function test_BeforeSwap_ExactInput_USDCtoUSDT_FeeOnOutput() public {
        // 1,000,000 USDC in → 999,900 USDT out (1 bp fee on output) at parity
        uint256 usdcIn = 1_000_000;

        SwapParams memory sp = SwapParams({
            // token0 -> token1 if USDC is currency0; otherwise token1 -> token0
            zeroForOne: usdcIs0,
            amountSpecified: int256(usdcIn), // exact-input
            sqrtPriceLimitX96: 0
        });

        vm.prank(address(poolManager)); // poolManager is msg.sender for beforeSwap
        (, BeforeSwapDelta delta,) = hook.beforeSwap(address(0), stableKey, sp, "");

        // net USDT (output) after 1bp fee at parity
        uint256 usdtNet = (usdcIn * 9_999) / 10_000;
        (int256 d0, int256 d1) = _decodeBeforeSwap(delta);

        if (usdcIs0) {
            // token0 = USDC, token1 = USDT
            assertEq(d0, -int256(usdcIn), "USDC in (amount0)");
            assertEq(d1, int256(usdtNet), "USDT out net (amount1)");
        } else {
            // token0 = USDT, token1 = USDC (swap is 1->0)
            assertEq(d0, int256(usdtNet), "USDT out net (amount0)");
            assertEq(d1, -int256(usdcIn), "USDC in (amount1)");
        }
    }

    function test_BeforeSwap_ExactOutput_USDTtoUSDC_FeeOnOutput() public {
        // Want exactly 1,000,000 USDC net out; fee on output ⇒ gross = ceil(net / 0.9999)
        uint256 usdcOutNet = 1_000_000;
        uint256 usdtIn = (usdcOutNet * 10_000 + 9_999) / 9_999; // ceil division

        SwapParams memory sp = SwapParams({
            // USDT -> USDC is zeroForOne = false if USDC is token0, else true
            zeroForOne: !usdcIs0,
            amountSpecified: -int256(usdcOutNet), // exact-output
            sqrtPriceLimitX96: 0
        });

        vm.prank(address(poolManager)); // poolManager is msg.sender for beforeSwap
        (, BeforeSwapDelta delta,) = hook.beforeSwap(address(0), stableKey, sp, "");
        (int256 d0, int256 d1) = _decodeBeforeSwap(delta);

        if (usdcIs0) {
            // token0 = USDC, token1 = USDT (1->0)
            assertEq(d0, int256(usdcOutNet), "USDC out net (amount0)");
            assertEq(d1, -int256(usdtIn), "USDT in (amount1)");
        } else {
            // token0 = USDT, token1 = USDC (0->1)
            assertEq(d0, -int256(usdtIn), "USDT in (amount0)");
            assertEq(d1, int256(usdcOutNet), "USDC out net (amount1)");
        }
    }

    /* --------------------------
       Tests: Rehypothecation behavior
    -------------------------- */

    function test_Rehypothecate_Deposit_LendsExcess() public {
        // Enable rehypothecation (90%) & keep 10% idle (defaults)
        hook.setRehypothecation(9_000); // 90%
        // (targetIdleBps already 1_000 = 10%)

        address usdcAddr = Currency.unwrap(USDC);
        uint256 amount = 1_000_000; // 1,000 USDC

        IERC20(usdcAddr).approve(address(hook), amount);
        hook.depositUSDC(amount);

        // After deposit, hook should lend out 900,000 and keep 100,000 idle
        uint256 lent = lending.balances(address(hook), usdcAddr);
        uint256 idle = IERC20(usdcAddr).balanceOf(address(hook));

        assertEq(lent, 900_000, "lent 90%");
        assertEq(idle, 100_000, "idle 10%");
    }

    function _decodeBeforeSwap(BeforeSwapDelta delta) internal pure returns (int256 d0, int256 d1) {
        // BeforeSwapDelta packs two signed int128s into one 256-bit word:
        // lower 128 bits = amount0, upper 128 bits = amount1.
        int256 raw = BeforeSwapDelta.unwrap(delta);
        int128 a0 = int128(raw); // take lower 128 (signed)
        int128 a1 = int128(raw >> 128); // arithmetic shift right → signed upper 128
        d0 = int256(a0);
        d1 = int256(a1);
    }
}
