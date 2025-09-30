// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/* =========================
   Uniswap v4 imports
   ========================= */
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IPoolManager, SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

/* =========================
   ERC20 utils & Math
   ========================= */
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/* =========================
   External interfaces
   ========================= */
import {ILendingAdapter} from "./Interfaces/ILendingAdapter.sol";
import {IUniswapV3PoolLike} from "./Interfaces/IUniswapV3PoolLike.sol";

/* ============================================================
   DavidStableHook
   ============================================================ */
contract DavidStableHook is BaseHook, Ownable {
    using SafeERC20 for IERC20;
    using PoolIdLibrary for PoolKey;

    /* ---------- Errors ---------- */
    error AddLiquidityNotAllowed();
    error LPAmountInvalid();
    error BadOraclePrice();
    error SwapAmountError();
    error MaxRehypoError();
    error MaxIdleError();
    error MaxBandError();
    error MaxHystError();
    error USDCDepositClosed();
    error USDTDepositClosed();
    error LiquidityLockedError();
    error ZeroAddressError();
    error IncorrectPoolError();
    error PoolTokensMismatch();
    error IncorrectDecimals();
    error DeltaOverflow();

    /* ---------- Constants / Parameters ---------- */
    uint256 public constant ONE = 1e18; // all prices scaled to 1e18
    uint256 public constant BPS_DEN = 10_000; // bps denominator
    uint256 public constant FEE_BPS = 1; // 1 bp on each swap
    uint256 public rehypoBps = 9_000; // 90% rehypothecation
    uint256 public targetIdleBps = 1_000; // keep ~10% idle in wallet

    // Deposit gating band around parity with hysteresis
    uint256 public bandBps = 50; // 0.50%
    uint256 public hysteresisBps = 15; // 0.15%

    /* ---------- Tokens ---------- */
    IERC20 public immutable usdc;
    uint8 public constant USDC_DECIMALS = 6;
    IERC20 public immutable usdt;
    uint8 public constant USDT_DECIMALS = 6;

    /* ---------- Oracle sources (Uniswap V3 TWAP) ---------- */
    IUniswapV3PoolLike public immutable v3EthUsdcPool; // WETH/USDC
    IUniswapV3PoolLike public immutable v3EthUsdtPool; // WETH/USDT
    address public immutable weth;
    uint32 public immutable twapSeconds;
    uint256 constant Q192 = 2 ** 192;

    /* ---------- Lending ---------- */
    ILendingAdapter public lending;

    /* ---------- Per-asset shares ---------- */
    mapping(address => uint256) public usdcShares;
    mapping(address => uint256) public usdtShares;
    uint256 public totalUsdcShares;
    uint256 public totalUsdtShares;

    /* ---------- Deposit windows (gated) ---------- */
    bool public usdcDepositsOpen = true;
    bool public usdtDepositsOpen = true;

    /* ---------- Events ---------- */
    event Deposited(address indexed user, address indexed token, uint256 amount, uint256 shares);
    event Withdrawn(address indexed user, address indexed token, uint256 req, uint256 paid);
    event DepositWindows(bool usdcOpen, bool usdtOpen);
    event OracleBandsUpdated(uint256 bandBps, uint256 hysteresisBps);
    event RehypothecationUpdated(uint256 rehypoBps);
    event TargetIdleUpdated(uint256 targetIdleBps);

    /* ---------- Constructor ---------- */
    constructor(
        IERC20 _usdc,
        IERC20 _usdt,
        IPoolManager _poolManager,
        address _weth, // WETH address (18 decimals)
        IUniswapV3PoolLike _v3EthUsdc, // V3 pool for WETH/USDC (largest/desired fee tier)
        IUniswapV3PoolLike _v3EthUsdt, // V3 pool for WETH/USDT (largest/desired fee tier)
        uint32 _twapSeconds, // TWAP window (e.g. 300)
        ILendingAdapter _lending,
        address _owner
    ) BaseHook(_poolManager) Ownable(_owner) {
        usdc = _usdc;
        usdt = _usdt;
        lending = _lending;

        // ---- Set TWAP config & pools ----
        if (_twapSeconds < 300 || _twapSeconds > 900) revert BadOraclePrice(); // window must be 5-15 min
        twapSeconds = _twapSeconds;
        weth = _weth;
        v3EthUsdcPool = _v3EthUsdc;
        v3EthUsdtPool = _v3EthUsdt;

        // ---- Constructor sanity checks (token wiring) ----

        address usdcAddr = address(_usdc);
        if (IERC20Metadata(address(_usdc)).decimals() != USDC_DECIMALS) revert IncorrectDecimals();
        address usdtAddr = address(_usdt);
        if (IERC20Metadata(address(_usdt)).decimals() != USDT_DECIMALS) revert IncorrectDecimals();
        if (weth == address(0) || usdcAddr == address(0) || usdtAddr == address(0)) revert ZeroAddressError();
        // V3 pool token membership checks (order can be either way)
        {
            address t0 = v3EthUsdcPool.token0();
            address t1 = v3EthUsdcPool.token1();
            bool ok = (t0 == weth && t1 == usdcAddr) || (t0 == usdcAddr && t1 == weth);
            if (!ok) revert IncorrectPoolError();
        }
        {
            address t0 = v3EthUsdtPool.token0();
            address t1 = v3EthUsdtPool.token1();
            bool ok = (t0 == weth && t1 == usdtAddr) || (t0 == usdtAddr && t1 == weth);
            if (!ok) revert IncorrectPoolError();
        }

        // (Optional—uncomment to pin fee tiers explicitly)
        // if (v3EthUsdcPool.fee() != 500) revert IncorrectPoolError();
        // if (v3EthUsdtPool.fee() != 500) revert IncorrectPoolError();
    }

    /* ============================================================
                                Hooks
       ============================================================ */
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: false,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: false,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    function beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        override
        onlyPoolManager
        returns (bytes4)
    {
        revert AddLiquidityNotAllowed();
    }

    /// Oracle-priced swap with infinite depth at price = min(oracle, 1e18).
    /// Supports exact-input (amountSpecified > 0) and exact-output (amountSpecified < 0).
    /// Returns non-zero deltas (manager settles). No direct token transfers here.
    function beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        external
        override
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        uint256 price = _clampedPrice(); // USDC/USDT * 1e18, clamped to ≤ 1e18
        if (price == 0) revert BadOraclePrice();

        // Orientation: which side is token0?
        bool token0IsUSDC = (Currency.unwrap(key.currency0) == address(usdc));
        // Direction in human terms
        bool isUSDCtoUSDT = (params.zeroForOne && token0IsUSDC) || (!params.zeroForOne && !token0IsUSDC);

        bool exactInput = params.amountSpecified > 0; // >0 exact-in, <0 exact-out
        uint256 q = exactInput ? uint256(params.amountSpecified) : uint256(-params.amountSpecified);
        if (q == 0) revert SwapAmountError();

        // Compute amounts in the actual asset terms
        uint256 inAmt; // amount trader pays (in the input token)
        uint256 outNet; // amount trader receives (in the output token), net of fee

        if (isUSDCtoUSDT) {
            // USDC -> USDT using price (USDC/USDT) on 1e18
            if (exactInput) {
                inAmt = q; // USDC in
                uint256 grossOut = Math.mulDiv(inAmt, ONE, price); // USDT before fee
                uint256 fee = (grossOut * FEE_BPS) / BPS_DEN;
                outNet = grossOut - fee; // USDT to trader
            } else {
                // exact output: want q (USDT) net
                outNet = q;
                uint256 denom = BPS_DEN - FEE_BPS;
                uint256 gross = Math.mulDiv(outNet, BPS_DEN, denom);
                if (mulmod(outNet, BPS_DEN, denom) != 0) gross++; // ceil
                inAmt = _mulDivUp(gross, price, ONE); // USDC in (ceil)
            }

            _ensureLiquidity(address(usdt), outNet);

            // Map to (amount0, amount1) deltas
            int128 a0;
            int128 a1;
            if (token0IsUSDC) {
                // token0=USDC, token1=USDT
                if (inAmt > type(uint128).max || outNet > type(uint128).max) revert DeltaOverflow();
                a0 = -int128(int256(inAmt)); // USDC in
                a1 = int128(int256(outNet)); // USDT out
            } else {
                // token0=USDT, token1=USDC
                if (inAmt > type(uint128).max || outNet > type(uint128).max) revert DeltaOverflow();
                a0 = int128(int256(outNet)); // USDT out
                a1 = -int128(int256(inAmt)); // USDC in
            }
            return (this.beforeSwap.selector, toBeforeSwapDelta(a1, a0), 0);
        } else {
            // USDT -> USDC (reverse)
            if (exactInput) {
                inAmt = q; // USDT in
                uint256 grossOut = Math.mulDiv(inAmt, price, ONE); // USDC before fee
                uint256 fee = (grossOut * FEE_BPS) / BPS_DEN;
                outNet = grossOut - fee; // USDC to trader
            } else {
                // exact output: want q (USDC) net
                outNet = q;
                uint256 denom = BPS_DEN - FEE_BPS;
                uint256 gross = Math.mulDiv(outNet, BPS_DEN, denom);
                if (mulmod(outNet, BPS_DEN, denom) != 0) gross++; // ceil
                inAmt = _mulDivUp(gross, ONE, price); // USDT in (ceil)
            }

            _ensureLiquidity(address(usdc), outNet);

            int128 a0;
            int128 a1;
            if (token0IsUSDC) {
                // token0=USDC, token1=USDT
                if (inAmt > type(uint128).max || outNet > type(uint128).max) revert DeltaOverflow();
                a0 = int128(int256(outNet)); // USDC out
                a1 = -int128(int256(inAmt)); // USDT in
            } else {
                // token0=USDT, token1=USDC
                if (inAmt > type(uint128).max || outNet > type(uint128).max) revert DeltaOverflow();
                a0 = -int128(int256(inAmt)); // USDT in
                a1 = int128(int256(outNet)); // USDC out
            }
            return (this.beforeSwap.selector, toBeforeSwapDelta(a1, a0), 0);
        }
    }

    /* ============================================================
                        LP deposit / withdraw
       ============================================================ */
    function depositBothAssets(uint256 usdcAmount, uint256 usdtAmount) external {
        depositUSDC(usdcAmount);
        depositUSDT(usdtAmount);
    }

    function depositUSDC(uint256 amount) public {
        _updateDepositWindows();
        if (!usdcDepositsOpen) revert USDCDepositClosed();
        if (amount == 0) revert LPAmountInvalid();

        uint256 shares = _mintShares(amount, true);
        emit Deposited(msg.sender, address(usdc), amount, shares);

        usdc.safeTransferFrom(msg.sender, address(this), amount);
        _maybeRehypothecate(address(usdc));
    }

    function depositUSDT(uint256 amount) public {
        _updateDepositWindows();
        if (!usdtDepositsOpen) revert USDTDepositClosed();
        if (amount == 0) revert LPAmountInvalid();

        uint256 shares = _mintShares(amount, false);
        emit Deposited(msg.sender, address(usdt), amount, shares);

        usdt.safeTransferFrom(msg.sender, address(this), amount);
        _maybeRehypothecate(address(usdt));
    }

    function withdrawAllAssets() external returns (uint256 usdcPaid, uint256 usdtPaid) {
        usdcPaid = withdrawUSDC(usdcShares[msg.sender]);
        usdtPaid = withdrawUSDT(usdtShares[msg.sender]);
    }

    function withdrawBothAssets(uint256 usdcSharesToBurn, uint256 usdtSharesToBurn)
        external
        returns (uint256 usdcPaid, uint256 usdtPaid)
    {
        usdcPaid = withdrawUSDC(usdcSharesToBurn);
        usdtPaid = withdrawUSDT(usdtSharesToBurn);
    }

    /**
     * @dev Pro-rata USDC withdrawal.
     * User receives their fraction of total equity:  amt = shares * equity / totalShares,
     * where `equity` = idle + lent (pre-withdraw). `_payOut` may pull from lending and
     * returns the actual `paid` amount delivered (can be < `amt` due to rounding/fees).
     *
     * Example:
     *   equity = 1_200 USDC, totalShares = 1_090, user redeems shares = 90
     *   amt = 90 * 1_200 / 1_090 ≈ 99.08 USDC  -> target
     *   paid = _payOut(USDC, amt)  // e.g., pays ~99.08 USDC
     *   Burn 90 shares from user and total supply before payout.
     */
    function withdrawUSDC(uint256 shares) public returns (uint256 paid) {
        uint256 user = usdcShares[msg.sender];
        if (shares == 0 || shares > user) revert LPAmountInvalid();

        uint256 equity = _usdcTotalBalanceHeld();
        uint256 ts = totalUsdcShares;
        uint256 amt = (shares * equity) / (ts == 0 ? 1 : ts);

        usdcShares[msg.sender] = user - shares;
        totalUsdcShares = ts - shares;

        paid = _payOut(address(usdc), amt);
        usdc.safeTransfer(msg.sender, paid);
        emit Withdrawn(msg.sender, address(usdc), amt, paid);
    }

    function withdrawUSDT(uint256 shares) public returns (uint256 paid) {
        uint256 user = usdtShares[msg.sender];
        if (shares == 0 || shares > user) revert LPAmountInvalid();

        uint256 equity = _usdtTotalBalanceHeld();
        uint256 ts = totalUsdtShares;
        uint256 amt = (shares * equity) / (ts == 0 ? 1 : ts);

        usdtShares[msg.sender] = user - shares;
        totalUsdtShares = ts - shares;

        paid = _payOut(address(usdt), amt);
        usdt.safeTransfer(msg.sender, paid);
        emit Withdrawn(msg.sender, address(usdt), amt, paid);
    }

    /* ============================================================
                          Oracle & gating
       ============================================================ */
    /// @dev returns USDC/USDT * 1e18 from V3 TWAP legs, clamped to ≤ 1e18
    function _clampedPrice() internal view returns (uint256 price) {
        price = _usdcPerUsdt();
        if (price > ONE) price = ONE;
    }

    /// @dev price(USDC/USDT) = (ETH/USDT) / (ETH/USDC), both from V3 TWAP and scaled to 1e18
    function _usdcPerUsdt() internal view returns (uint256) {
        uint256 ethInUsdc = _twapQuote1e18(v3EthUsdcPool, weth, address(usdc), twapSeconds); // USDC per 1 weth
        uint256 ethInUsdt = _twapQuote1e18(v3EthUsdtPool, weth, address(usdt), twapSeconds); // USDT per 1 weth
        if (ethInUsdc == 0 || ethInUsdt == 0) revert BadOraclePrice();
        return Math.mulDiv(ethInUsdt, ONE, ethInUsdc); // (ETH/USDT) / (ETH/USDC) -> USDC/USDT
    }

    /// @notice TWAP quote of `quote` per 1 `base` (scaled 1e18) from a V3 pool over `secondsAgo`.
    function _twapQuote1e18(IUniswapV3PoolLike pool, address base, address quote, uint32 secondsAgo)
        internal
        view
        returns (uint256)
    {
        // Pool must contain base and quote (order agnostic)
        address t0 = pool.token0();
        address t1 = pool.token1();
        if (!((t0 == base && t1 == quote) || (t0 == quote && t1 == base))) revert PoolTokensMismatch();

        // 1) TWAP mean tick
        int24 meanTick = _twapMeanTick(pool, secondsAgo);

        // 2) Tick -> sqrtPriceX96 -> ratioX192
        uint160 sqrtX96 = TickMath.getSqrtPriceAtTick(meanTick);
        uint256 ratioX192 = uint256(sqrtX96) * uint256(sqrtX96);

        // 3) Adjust by decimals and orientation to get quote/base on 1e18 scale
        uint8 dec0 = IERC20Metadata(t0).decimals();
        uint8 dec1 = IERC20Metadata(t1).decimals();

        if (base == t0) {
            // price = token1 per token0 = (ratioX192 / Q192) * 10^(dec1 - dec0)
            (uint256 num, uint256 den) = _ratioWithDecimalAdjust(ratioX192, Q192, dec1, dec0);
            return Math.mulDiv(num, ONE, den);
        } else {
            // base == t1, quote == t0: price = token0 per token1 = (Q192 / ratioX192) * 10^(dec0 - dec1)
            (uint256 num, uint256 den) = _ratioWithDecimalAdjust(Q192, ratioX192, dec0, dec1);
            return Math.mulDiv(num, ONE, den);
        }
    }

    /// @dev Mean tick over the last `secondsAgo` seconds using pool.observe; rounds toward negative infinity.
    function _twapMeanTick(IUniswapV3PoolLike pool, uint32 secondsAgo) internal view returns (int24) {
        uint32[] memory secs = new uint32[](2);
        secs[0] = secondsAgo;
        secs[1] = 0;

        (int56[] memory tickCums,) = pool.observe(secs);
        int56 tickDelta = tickCums[1] - tickCums[0];

        int24 meanTick = int24(tickDelta / int56(uint56(secondsAgo)));
        if (tickDelta < 0 && (tickDelta % int56(uint56(secondsAgo)) != 0)) {
            meanTick--;
        }
        return meanTick;
    }

    /// @dev Applies 10^(decNum - decDen) to (num/den) without overflow.
    /// If decDiff >= 0 multiply numerator; else multiply denominator.
    function _ratioWithDecimalAdjust(uint256 num, uint256 den, uint8 decNum, uint8 decDen)
        internal
        pure
        returns (uint256 adjNum, uint256 adjDen)
    {
        adjNum = num;
        adjDen = den;
        int256 decDiff = int256(uint256(decNum)) - int256(uint256(decDen));
        if (decDiff > 0) {
            adjNum = adjNum * (10 ** uint256(decDiff));
        } else if (decDiff < 0) {
            adjDen = adjDen * (10 ** uint256(-decDiff));
        }
    }

    /**
     * @dev Deposit gating with hysteresis (ONLY deposits are gated; swaps are not).
     *
     * Let P = USDC/USDT (parity = 1.0000). Given bandBps = b and hysteresisBps = h (h ≤ b):
     *
     * Close thresholds (outer band):
     *   upperClose  = 1 + b/10_000    // if P > upperClose  → close USDT deposits
     *   lowerClose  = 1 - b/10_000    // if P < lowerClose  → close USDC deposits
     *
     * Reopen thresholds (inner band, shrunk by hysteresis):
     *   inner       = b - h
     *   upperReopen = 1 + inner/10_000  // reopen USDT deposits when P ≤ upperReopen
     *   lowerReopen = 1 - inner/10_000  // reopen USDC deposits when P ≥ lowerReopen
     *
     * Example (b = 50 bps, h = 15 bps):
     *   Close:   P > 1.0050 → close USDT deposits
     *            P < 0.9950 → close USDC deposits
     *   Reopen:  USDT reopens when P ≤ 1.0035
     *            USDC reopens when P ≥ 0.9965
     */
    function _updateDepositWindows() internal {
        uint256 rawPrice = _usdcPerUsdt();

        uint256 band = bandBps;
        uint256 hyst = hysteresisBps; // setBands enforces hyst <= band

        // Close thresholds (outer band)
        uint256 upperClose = ONE + (ONE * band) / BPS_DEN; // 1 + band (1.0050 if band=50)
        uint256 lowerClose = ONE - (ONE * band) / BPS_DEN; // 1 - band (0.9950 if band=50)

        // Reopen thresholds (inner band = band - hysteresis)
        uint256 inner = band - hyst;
        uint256 upperReopen = ONE + (ONE * inner) / BPS_DEN; // 1 + band - hyst (1.0035 if band=50,hyst=15)
        uint256 lowerReopen = ONE - (ONE * inner) / BPS_DEN; // 1 - band + hyst (0.9965 if band=50,hyst=15)

        bool usdcOpen = usdcDepositsOpen;
        bool usdtOpen = usdtDepositsOpen;

        // USDT window: close when USDC/USDT too high; reopen only if previously closed and price falls enough
        if (rawPrice > upperClose) {
            usdtOpen = false;
        } else if (!usdtOpen && rawPrice <= upperReopen) {
            usdtOpen = true;
        }

        // USDC window: close when USDC/USDT too low; reopen only if previously closed and price rises enough
        if (rawPrice < lowerClose) {
            usdcOpen = false;
        } else if (!usdcOpen && rawPrice >= lowerReopen) {
            usdcOpen = true;
        }

        if (usdcOpen != usdcDepositsOpen || usdtOpen != usdtDepositsOpen) {
            usdcDepositsOpen = usdcOpen;
            usdtDepositsOpen = usdtOpen;
            emit DepositWindows(usdcOpen, usdtOpen);
        }
    }

    /* ============================================================
                       Rehypothecation helpers
       ============================================================ */
    function _maybeRehypothecate(address token) internal {
        uint256 idle = IERC20(token).balanceOf(address(this));
        uint256 lent = lending.balance(token, address(this)); // adapter's lent balance for this contract
        uint256 total = idle + lent;
        if (total == 0) return;

        // Target idle = % of total (idle + lent)
        uint256 targetIdle = (total * targetIdleBps) / BPS_DEN;

        if (idle < targetIdle) {
            // Pull back from lending to reach target (up to what's available)
            uint256 toWithdraw = targetIdle - idle;
            if (toWithdraw > lent) toWithdraw = lent;
            if (toWithdraw != 0) {
                // If adapter needs a recipient, use: lending.withdraw(token, toWithdraw, address(this));
                lending.withdraw(token, toWithdraw);
            }
            return; // don't lend in the same call
        }

        // Idle >= target: lend the EXCESS, but enforce a max-lent cap = rehypoBps of total
        uint256 maxLent = (total * rehypoBps) / BPS_DEN;
        if (lent >= maxLent) return;

        uint256 toLend = idle - targetIdle; // excess idle
        uint256 room = maxLent - lent; // how much more we can lend
        if (toLend > room) toLend = room;
        if (toLend != 0) {
            IERC20(token).approve(address(lending), 0);
            IERC20(token).approve(address(lending), toLend);
            lending.deposit(token, toLend);
        }
    }

    function _ensureLiquidity(address token, uint256 need) internal {
        uint256 bal = IERC20(token).balanceOf(address(this));
        if (bal >= need) return;
        // TODO allow partial fills if adapter can’t deliver full amount
        lending.withdraw(token, need - bal);
    }

    function _payOut(address token, uint256 amount) internal returns (uint256 paid) {
        uint256 bal = IERC20(token).balanceOf(address(this));
        if (bal < amount) {
            lending.withdraw(token, amount - bal);
            bal = IERC20(token).balanceOf(address(this));
        }
        if (bal < amount) revert LiquidityLockedError();
        return amount;
    }

    function _usdcTotalBalanceHeld() internal view returns (uint256) {
        return usdc.balanceOf(address(this)) + lending.balance(address(usdc), address(this));
    }

    function _usdtTotalBalanceHeld() internal view returns (uint256) {
        return usdt.balanceOf(address(this)) + lending.balance(address(usdt), address(this));
    }

    /* ============================================================
                              Admin
       ============================================================ */
    function setBands(uint256 _bandBps, uint256 _hystBps) external onlyOwner {
        if (_bandBps > 500) revert MaxBandError(); // cap at 5.00%
        if (_hystBps > _bandBps) revert MaxHystError();
        bandBps = _bandBps;
        hysteresisBps = _hystBps;
        emit OracleBandsUpdated(_bandBps, _hystBps);
    }

    function setRehypothecation(uint256 _rehypoBps) external onlyOwner {
        if (_rehypoBps > 9_900) revert MaxRehypoError();
        rehypoBps = _rehypoBps;
        emit RehypothecationUpdated(_rehypoBps);
    }

    function setTargetIdle(uint256 _targetIdleBps) external onlyOwner {
        if (_targetIdleBps > 5_000) revert MaxIdleError();
        targetIdleBps = _targetIdleBps;
        emit TargetIdleUpdated(_targetIdleBps);
    }

    /* ============================================================
                           Utils & Shares
       ============================================================ */
    /**
     * @dev Example (USDC side, brief):
     * PricePerShare = equity / totalShares  (equity is read BEFORE the depositor’s funds arrive).
     * - Bootstrap: equity=0 or totalShares=0  -> shares = amount.
     * - Later (with PnL): equity=1100, totalShares=1000, amount=100
     *     shares = 100 * 1000 / 1100 = 90 (floored).
     *     After transfer: equity≈1200, totalShares=1090, PPS≈1200/1090≈1.1009.
     *     Depositor’s value ≈ 90 * 1.1009 ≈ 99.08 (tiny rounding loss from integer math).
     * - Loss case: equity=800, totalShares=1000, amount=200 -> shares=250 (buys in “cheaper”).
     */
    function _mintShares(uint256 amount, bool isUSDC) internal returns (uint256 shares) {
        if (amount == 0) revert LPAmountInvalid();

        if (isUSDC) {
            uint256 equity = _usdcTotalBalanceHeld(); // BEFORE this deposit hits balances
            uint256 ts = totalUsdcShares;
            shares = (ts == 0 || equity == 0) ? amount : (amount * ts) / equity;
            if (shares == 0) shares = 1; // avoid dust-loss on tiny first joiners
            usdcShares[msg.sender] += shares;
            totalUsdcShares = ts + shares;
        } else {
            uint256 equity = _usdtTotalBalanceHeld();
            uint256 ts = totalUsdtShares;
            shares = (ts == 0 || equity == 0) ? amount : (amount * ts) / equity;
            if (shares == 0) shares = 1;
            usdtShares[msg.sender] += shares;
            totalUsdtShares = ts + shares;
        }
    }

    /// @dev 512-bit mulDiv with rounding UP using mulmod to detect remainder.
    function _mulDivUp(uint256 x, uint256 y, uint256 z) internal pure returns (uint256 q) {
        q = Math.mulDiv(x, y, z); // floor
        if (mulmod(x, y, z) != 0) q++; // bump if remainder
    }
}
