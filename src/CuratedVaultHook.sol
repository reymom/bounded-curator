// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@uniswap/v4-periphery/src/utils/BaseHook.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

import {IPriceReference} from "./interfaces/IPriceReference.sol";
import {ReferencePrice} from "./libraries/ReferencePrice.sol";

/// @title CuratedVaultHook
/// @notice The vault and the hook of one Uniswap v4 pool. Depositors hold shares of a single
/// concentrated position that only this contract can own. A curator moves the position's range by
/// signing intents; anyone can submit one, and it only executes when the range it asks for agrees
/// with a price reference read in the same transaction.
///
/// What holds regardless of the curator and of the reference:
/// - Swaps never touch the reference. The hook has no swap callbacks.
/// - Withdrawals are in kind, pro rata, and need no signature, no reference and no curator. The hook
///   has no remove-liquidity callback.
/// - No reference in this block means no rebalance: the position stays where it is.
/// - The minimum range width, the number of rebalances per block and the largest distance from the
///   reference are fixed at deployment. A signed intent can only be stricter.
///
/// @dev Hook permissions: `beforeInitialize` (binds the one pool, initialised by this contract) and
/// `beforeAddLiquidity` (this contract is the pool's only liquidity provider). No return-delta flags.
contract CuratedVaultHook is BaseHook, ERC20, EIP712, IUnlockCallback {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;
    using SafeERC20 for IERC20;

    //--------//
    // Types  //
    //--------//

    /// @notice Deployment parameters.
    /// @param priceReference The price reference. Its base and quote tokens must be the pool's two currencies.
    /// @param owner Initialises the pool and appoints the curator.
    /// @param curator Signer of rebalance intents. An EOA or an ERC-1271 contract.
    /// @param minRangeWidth Smallest `tickUpper - tickLower` a position may have.
    /// @param maxRebalancesPerBlock Largest number of rebalances executed in one block.
    /// @param deviationCeilingBps Largest distance between a new range's centre and the reference.
    /// @param poolDeviationCeilingBps Largest distance between the pool's price and the reference at
    /// which liquidity may be placed in a range that contains the pool's price.
    struct Params {
        IPoolManager poolManager;
        IPriceReference priceReference;
        address owner;
        address curator;
        Currency currency0;
        Currency currency1;
        uint24 fee;
        int24 tickSpacing;
        int24 minRangeWidth;
        uint32 maxRebalancesPerBlock;
        uint16 deviationCeilingBps;
        uint16 poolDeviationCeilingBps;
    }

    /// @notice What the curator signs (EIP-712; the domain carries the chain id and this contract).
    /// @param tickLower Lower tick of the range to move the position to.
    /// @param tickUpper Upper tick of that range.
    /// @param maxDeviationBps Largest distance the curator accepts between the range's centre and the
    /// reference. Capped by `deviationCeilingBps`.
    /// @param deadline Last timestamp at which the intent may execute.
    /// @param nonce Must equal `nonce`. Executing an intent consumes it, which voids every other
    /// intent signed with the same value.
    struct RebalanceIntent {
        int24 tickLower;
        int24 tickUpper;
        uint16 maxDeviationBps;
        uint48 deadline;
        uint256 nonce;
    }

    /// @notice Why a validly signed intent did not execute.
    enum Refusal {
        None,
        Expired,
        InvalidRange,
        RangeTooNarrow,
        RateLimited,
        NoReference,
        RangeOffReference,
        PoolOffReference
    }

    /// @dev What a check of an intent found. Zero where the check stopped before reading it.
    struct Check {
        bytes32 intentHash;
        Refusal refusal;
        uint256 refMid;
        uint256 venuesUsed;
        uint160 refSqrtPriceX96;
        int24 rangeCentre;
        uint256 rangeDeviationBps;
        uint256 poolDeviationBps;
    }

    enum Action {
        Deposit,
        Withdraw,
        Rebalance
    }

    //------------//
    // Constants  //
    //------------//

    bytes32 public constant REBALANCE_INTENT_TYPEHASH = keccak256(
        "RebalanceIntent(int24 tickLower,int24 tickUpper,uint16 maxDeviationBps,uint48 deadline,uint256 nonce)"
    );
    /// @notice Shares locked forever by the first deposit, so the supply never returns to zero.
    uint256 public constant MINIMUM_SHARES = 1000;
    /// @notice Smallest deposit that may start an empty vault.
    uint256 public constant MINIMUM_FIRST_DEPOSIT = 1e6;
    uint256 internal constant BPS = 10_000;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;
    /// @dev keccak256("CuratedVaultHook.lock"), a transient storage slot.
    bytes32 internal constant LOCK_SLOT = 0xda1e988b879989d7d291fe1aee3d19b9b4610bb9503b415e846b7aae2f5f0472;

    //------------//
    // Immutables //
    //------------//

    IPriceReference public immutable priceReference;
    /// @notice True when the reference's base token is the pool's currency0.
    bool public immutable baseIsCurrency0;
    Currency public immutable currency0;
    Currency public immutable currency1;
    uint24 public immutable fee;
    int24 public immutable tickSpacing;
    PoolId public immutable poolId;
    int24 public immutable minRangeWidth;
    uint32 public immutable maxRebalancesPerBlock;
    uint16 public immutable deviationCeilingBps;
    uint16 public immutable poolDeviationCeilingBps;

    //----------//
    // Storage  //
    //----------//

    address public owner;
    address public curator;
    /// @notice The nonce the next executable intent must carry.
    uint256 public nonce;
    /// @notice The range of the vault's position.
    int24 public tickLower;
    int24 public tickUpper;
    bool public initialized;
    uint64 internal _lastRebalanceBlock;
    uint32 internal _rebalancesInBlock;

    //---------//
    // Events  //
    //---------//

    event Deposited(
        address indexed sender, address indexed recipient, uint256 shares, uint256 amount0, uint256 amount1
    );
    event Withdrawn(
        address indexed sender, address indexed recipient, uint256 shares, uint256 amount0, uint256 amount1
    );
    /// @notice A curator intent executed.
    /// @param intentHash EIP-712 digest of the intent.
    /// @param refMid Reference mid the range was checked against (quote per base, 1e18 scale).
    /// @param rangeCentre Centre tick of the new range.
    /// @param venuesUsed Venues behind the reference.
    event Rebalanced(bytes32 indexed intentHash, uint256 refMid, int24 rangeCentre, uint256 venuesUsed);
    /// @notice The detail of an executed rebalance, for a track record.
    event RebalanceDetail(
        bytes32 indexed intentHash,
        int24 tickLower,
        int24 tickUpper,
        uint256 rangeDeviationBps,
        uint256 poolDeviationBps,
        uint160 poolSqrtPriceX96,
        uint128 liquidity
    );
    /// @notice A validly signed intent was submitted through `tryRebalance` and not executed.
    /// @param refMid Reference mid at the refusal, zero when there was none or it was not read.
    event Refused(bytes32 indexed intentHash, Refusal reason, uint256 refMid);
    event CuratorSet(address indexed previousCurator, address indexed newCurator);
    event NonceInvalidated(uint256 newNonce);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    //---------//
    // Errors  //
    //---------//

    error NotOwner();
    error NotCurator();
    error ZeroAddress();
    error Reentrancy();
    error NativeCurrencyNotSupported();
    error ReferencePairMismatch();
    error InvalidCaps();
    error AlreadyInitialized();
    error NotInitialized();
    error OnlyVaultInitializes();
    error OnlyVaultAddsLiquidity();
    error InvalidRange();
    error ZeroShares();
    error FirstDepositTooSmall();
    error MaxAmountExceeded(uint256 amount0, uint256 amount1);
    error MinAmountNotMet(uint256 amount0, uint256 amount1);
    error InvalidSignature();
    error InvalidNonce(uint256 expected);
    error RebalanceRefused(Refusal reason);

    //------------//
    // Modifiers  //
    //------------//

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @dev One lock over deposits, withdrawals and rebalances, in transient storage. It is held
    /// across the reference read, which calls contracts this one does not control.
    modifier nonReentrant() {
        bytes32 slot = LOCK_SLOT;
        bool locked;
        assembly ("memory-safe") {
            locked := tload(slot)
        }
        if (locked) revert Reentrancy();
        assembly ("memory-safe") {
            tstore(slot, 1)
        }
        _;
        assembly ("memory-safe") {
            tstore(slot, 0)
        }
    }

    constructor(Params memory p)
        BaseHook(p.poolManager)
        ERC20("Curated Vault Share", "CVS")
        EIP712("CuratedVaultHook", "1")
    {
        if (p.owner == address(0) || p.curator == address(0)) revert ZeroAddress();
        if (p.currency0.isAddressZero()) revert NativeCurrencyNotSupported();
        address token0 = Currency.unwrap(p.currency0);
        address token1 = Currency.unwrap(p.currency1);
        address base = p.priceReference.base();
        address quote = p.priceReference.quote();
        if (!((base == token0 && quote == token1) || (base == token1 && quote == token0))) {
            revert ReferencePairMismatch();
        }
        if (
            p.minRangeWidth < p.tickSpacing || p.maxRebalancesPerBlock == 0 || p.deviationCeilingBps == 0
                || p.deviationCeilingBps > BPS || p.poolDeviationCeilingBps > BPS
        ) revert InvalidCaps();

        priceReference = p.priceReference;
        baseIsCurrency0 = base == token0;
        currency0 = p.currency0;
        currency1 = p.currency1;
        fee = p.fee;
        tickSpacing = p.tickSpacing;
        poolId = PoolKey(p.currency0, p.currency1, p.fee, p.tickSpacing, this).toId();
        minRangeWidth = p.minRangeWidth;
        maxRebalancesPerBlock = p.maxRebalancesPerBlock;
        deviationCeilingBps = p.deviationCeilingBps;
        poolDeviationCeilingBps = p.poolDeviationCeilingBps;

        owner = p.owner;
        curator = p.curator;
        emit OwnershipTransferred(address(0), p.owner);
        emit CuratorSet(address(0), p.curator);
    }

    //-------------------//
    // Hook permissions  //
    //-------------------//

    function getHookPermissions() public pure override returns (Hooks.Permissions memory permissions) {
        permissions.beforeInitialize = true;
        permissions.beforeAddLiquidity = true;
    }

    /// @dev The pool exists once, with the key this contract builds, at the price the owner chose.
    function _beforeInitialize(address sender, PoolKey calldata, uint160) internal view override returns (bytes4) {
        if (sender != address(this)) revert OnlyVaultInitializes();
        return this.beforeInitialize.selector;
    }

    /// @dev Depositors' shares are claims on the pool's whole liquidity only while nobody else adds any.
    function _beforeAddLiquidity(address sender, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        internal
        view
        override
        returns (bytes4)
    {
        if (sender != address(this)) revert OnlyVaultAddsLiquidity();
        return this.beforeAddLiquidity.selector;
    }

    //--------//
    // Admin  //
    //--------//

    /// @notice Creates the pool at `sqrtPriceX96` and sets the range the first deposits go to.
    function initializePool(uint160 sqrtPriceX96, int24 tickLower_, int24 tickUpper_) external onlyOwner {
        if (initialized) revert AlreadyInitialized();
        if (_rangeRefusal(tickLower_, tickUpper_) != Refusal.None) revert InvalidRange();
        initialized = true;
        tickLower = tickLower_;
        tickUpper = tickUpper_;
        poolManager.initialize(poolKey(), sqrtPriceX96);
    }

    function setCurator(address newCurator) external onlyOwner {
        if (newCurator == address(0)) revert ZeroAddress();
        emit CuratorSet(curator, newCurator);
        curator = newCurator;
        // Intents signed by the previous curator for the current nonce are void for the new one
        // anyway; the bump keeps the nonce a per-curator sequence.
        emit NonceInvalidated(++nonce);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    /// @notice Voids every intent signed with the current nonce.
    function invalidateNonce() external {
        if (msg.sender != curator) revert NotCurator();
        emit NonceInvalidated(++nonce);
    }

    //--------//
    // Views  //
    //--------//

    function poolKey() public view returns (PoolKey memory) {
        return PoolKey(currency0, currency1, fee, tickSpacing, this);
    }

    /// @notice Liquidity of the vault's position.
    function positionLiquidity() public view returns (uint128) {
        return poolManager.getPositionLiquidity(
            poolId, Position.calculatePositionKey(address(this), tickLower, tickUpper, bytes32(0))
        );
    }

    /// @notice Tokens held outside the position.
    function idleBalances() public view returns (uint256 idle0, uint256 idle1) {
        idle0 = currency0.balanceOfSelf();
        idle1 = currency1.balanceOfSelf();
    }

    /// @notice The vault's tokens at the pool's current price: the position's principal plus idle
    /// balances. Fees not yet collected are not counted.
    function totalAssets() external view returns (uint256 amount0, uint256 amount1) {
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        (amount0, amount1) = _amountsForLiquidity(sqrtPriceX96, tickLower, tickUpper, positionLiquidity());
        (uint256 idle0, uint256 idle1) = idleBalances();
        amount0 += idle0;
        amount1 += idle1;
    }

    /// @notice EIP-712 digest the curator signs for `intent`.
    function hashIntent(RebalanceIntent calldata intent) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(
                abi.encode(
                    REBALANCE_INTENT_TYPEHASH,
                    intent.tickLower,
                    intent.tickUpper,
                    intent.maxDeviationBps,
                    intent.deadline,
                    intent.nonce
                )
            )
        );
    }

    /// @notice The pool sqrt price that equals a reference mid, zero when it cannot be represented.
    function referenceSqrtPriceX96(uint256 refMid) external view returns (uint160) {
        return ReferencePrice.toSqrtPriceX96(refMid, baseIsCurrency0);
    }

    //----------------------//
    // Deposit and withdraw //
    //----------------------//

    /// @notice Mints `shares` for a pro rata addition to everything the vault holds: the position's
    /// liquidity and the idle balances, each rounded up.
    /// @dev While the vault holds nothing, `shares` is the liquidity added to the current range, and
    /// the very first deposit locks `MINIMUM_SHARES` of it.
    /// @param amount0Max Most currency0 the caller pays. Same for `amount1Max`.
    /// @return amount0 Currency0 paid. Same for `amount1`.
    function deposit(uint256 shares, uint256 amount0Max, uint256 amount1Max, address recipient)
        external
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        if (!initialized) revert NotInitialized();
        if (shares == 0) revert ZeroShares();
        if (recipient == address(0)) revert ZeroAddress();

        bytes memory result =
            poolManager.unlock(abi.encode(Action.Deposit, abi.encode(msg.sender, shares, amount0Max, amount1Max)));
        bool first;
        (amount0, amount1, first) = abi.decode(result, (uint256, uint256, bool));

        if (first && totalSupply() == 0) {
            _mint(DEAD, MINIMUM_SHARES);
            _mint(recipient, shares - MINIMUM_SHARES);
        } else {
            _mint(recipient, shares);
        }
        emit Deposited(msg.sender, recipient, shares, amount0, amount1);
    }

    /// @notice Burns `shares` for their pro rata part of the position and of the idle balances, in kind.
    /// @dev Depends on nothing but the pool: no signature, no reference, no curator.
    function withdraw(uint256 shares, uint256 amount0Min, uint256 amount1Min, address recipient)
        external
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        if (shares == 0) revert ZeroShares();
        if (recipient == address(0)) revert ZeroAddress();

        uint256 supply = totalSupply();
        _burn(msg.sender, shares);

        bytes memory result = poolManager.unlock(abi.encode(Action.Withdraw, abi.encode(recipient, shares, supply)));
        (amount0, amount1) = abi.decode(result, (uint256, uint256));
        if (amount0 < amount0Min || amount1 < amount1Min) revert MinAmountNotMet(amount0, amount1);

        emit Withdrawn(msg.sender, recipient, shares, amount0, amount1);
    }

    //------------//
    // Rebalance  //
    //------------//

    /// @notice Executes a curator intent, reverting `RebalanceRefused` when a check refuses it.
    function rebalance(RebalanceIntent calldata intent, bytes calldata signature) external nonReentrant {
        Check memory check = _check(intent, signature);
        if (check.refusal != Refusal.None) revert RebalanceRefused(check.refusal);
        _execute(intent, check);
    }

    /// @notice Executes a curator intent, or records why it was refused without reverting.
    /// @dev Still reverts for anything that is not the curator's current intent (signature, nonce):
    /// only what the curator signed belongs in the record.
    function tryRebalance(RebalanceIntent calldata intent, bytes calldata signature)
        external
        nonReentrant
        returns (bool executed, Refusal reason)
    {
        Check memory check = _check(intent, signature);
        if (check.refusal != Refusal.None) {
            emit Refused(check.intentHash, check.refusal, check.refMid);
            return (false, check.refusal);
        }
        _execute(intent, check);
        return (true, Refusal.None);
    }

    /// @dev Signature and nonce first (revert), then the cheap checks, then the reference.
    function _check(RebalanceIntent calldata intent, bytes calldata signature) internal returns (Check memory check) {
        if (!initialized) revert NotInitialized();
        check.intentHash = hashIntent(intent);
        if (!SignatureChecker.isValidSignatureNow(curator, check.intentHash, signature)) revert InvalidSignature();
        if (intent.nonce != nonce) revert InvalidNonce(nonce);

        if (block.timestamp > intent.deadline) {
            check.refusal = Refusal.Expired;
            return check;
        }
        check.refusal = _rangeRefusal(intent.tickLower, intent.tickUpper);
        if (check.refusal != Refusal.None) return check;
        if (_lastRebalanceBlock == block.number && _rebalancesInBlock >= maxRebalancesPerBlock) {
            check.refusal = Refusal.RateLimited;
            return check;
        }

        // The reference calls venues this contract does not control. The lock is held, the
        // PoolManager is not unlocked by this contract, and nothing has been written yet.
        try priceReference.tryRead() returns (bool ok, IPriceReference.Reading memory reading) {
            if (ok) {
                check.refMid = reading.mid;
                check.venuesUsed = reading.venuesUsed;
                check.refSqrtPriceX96 = ReferencePrice.toSqrtPriceX96(reading.mid, baseIsCurrency0);
            }
        } catch {}
        if (check.refSqrtPriceX96 == 0) {
            check.refusal = Refusal.NoReference;
            return check;
        }

        // The range must be centred on the reference, within the intent's bound and the deployment's.
        check.rangeCentre = (intent.tickLower + intent.tickUpper) / 2;
        check.rangeDeviationBps =
            ReferencePrice.deviationBps(TickMath.getSqrtPriceAtTick(check.rangeCentre), check.refSqrtPriceX96);
        uint256 bound = intent.maxDeviationBps < deviationCeilingBps ? intent.maxDeviationBps : deviationCeilingBps;
        if (check.rangeDeviationBps > bound) {
            check.refusal = Refusal.RangeOffReference;
            return check;
        }

        // Liquidity placed around a pool price that is off the reference is sold back to whoever
        // pushed it there. A range that does not contain the pool's price takes no such trade.
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        check.poolDeviationBps = ReferencePrice.deviationBps(sqrtPriceX96, check.refSqrtPriceX96);
        if (
            check.poolDeviationBps > poolDeviationCeilingBps
                && sqrtPriceX96 > TickMath.getSqrtPriceAtTick(intent.tickLower)
                && sqrtPriceX96 < TickMath.getSqrtPriceAtTick(intent.tickUpper)
        ) {
            check.refusal = Refusal.PoolOffReference;
        }
    }

    function _rangeRefusal(int24 lower, int24 upper) internal view returns (Refusal) {
        if (
            lower >= upper || lower % tickSpacing != 0 || upper % tickSpacing != 0
                || lower < TickMath.minUsableTick(tickSpacing) || upper > TickMath.maxUsableTick(tickSpacing)
        ) return Refusal.InvalidRange;
        if (upper - lower < minRangeWidth) return Refusal.RangeTooNarrow;
        return Refusal.None;
    }

    function _execute(RebalanceIntent calldata intent, Check memory check) internal {
        ++nonce;
        if (_lastRebalanceBlock == block.number) {
            ++_rebalancesInBlock;
        } else {
            _lastRebalanceBlock = uint64(block.number);
            _rebalancesInBlock = 1;
        }

        bytes memory result =
            poolManager.unlock(abi.encode(Action.Rebalance, abi.encode(intent.tickLower, intent.tickUpper)));
        (uint160 sqrtPriceX96, uint128 liquidity) = abi.decode(result, (uint160, uint128));

        emit Rebalanced(check.intentHash, check.refMid, check.rangeCentre, check.venuesUsed);
        emit RebalanceDetail(
            check.intentHash,
            intent.tickLower,
            intent.tickUpper,
            check.rangeDeviationBps,
            check.poolDeviationBps,
            sqrtPriceX96,
            liquidity
        );
    }

    //------------------//
    // Unlock callback  //
    //------------------//

    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        (Action action, bytes memory args) = abi.decode(data, (Action, bytes));
        if (action == Action.Deposit) return _onDeposit(args);
        if (action == Action.Withdraw) return _onWithdraw(args);
        return _onRebalance(args);
    }

    function _onDeposit(bytes memory args) internal returns (bytes memory) {
        (address payer, uint256 shares, uint256 amount0Max, uint256 amount1Max) =
            abi.decode(args, (address, uint256, uint256, uint256));

        (uint256 liquidityDelta, uint256 toIdle0, uint256 toIdle1, bool first) = _depositParts(shares);

        uint256 amount0 = toIdle0;
        uint256 amount1 = toIdle1;
        if (liquidityDelta != 0) {
            BalanceDelta delta = _modifyLiquidity(tickLower, tickUpper, int256(liquidityDelta));
            amount0 += uint256(uint128(-delta.amount0()));
            amount1 += uint256(uint128(-delta.amount1()));
        }
        if (amount0 > amount0Max || amount1 > amount1Max) revert MaxAmountExceeded(amount0, amount1);

        _settleFrom(currency0, payer, amount0 - toIdle0);
        _settleFrom(currency1, payer, amount1 - toIdle1);
        if (toIdle0 != 0) IERC20(Currency.unwrap(currency0)).safeTransferFrom(payer, address(this), toIdle0);
        if (toIdle1 != 0) IERC20(Currency.unwrap(currency1)).safeTransferFrom(payer, address(this), toIdle1);

        return abi.encode(amount0, amount1, first);
    }

    /// @dev What `shares` add to the position and to each idle balance, rounded up. Collects the
    /// position's fees first, so they belong to the supply that earned them.
    function _depositParts(uint256 shares)
        internal
        returns (uint256 liquidityDelta, uint256 toIdle0, uint256 toIdle1, bool first)
    {
        uint128 liquidity = positionLiquidity();
        if (liquidity != 0) _collectFees();
        (uint256 idle0, uint256 idle1) = idleBalances();

        // An empty vault (never used, or emptied down to nothing) starts over: shares are liquidity.
        first = liquidity == 0 && idle0 == 0 && idle1 == 0;
        if (first) {
            if (shares < MINIMUM_FIRST_DEPOSIT) revert FirstDepositTooSmall();
            liquidityDelta = shares;
        } else {
            uint256 supply = totalSupply();
            liquidityDelta = FullMath.mulDivRoundingUp(liquidity, shares, supply);
            toIdle0 = FullMath.mulDivRoundingUp(idle0, shares, supply);
            toIdle1 = FullMath.mulDivRoundingUp(idle1, shares, supply);
        }
    }

    /// @dev `supply` is the share supply before the burn.
    function _onWithdraw(bytes memory args) internal returns (bytes memory) {
        (address recipient, uint256 shares, uint256 supply) = abi.decode(args, (address, uint256, uint256));

        uint128 liquidity = positionLiquidity();
        if (liquidity != 0) _collectFees();
        (uint256 idle0, uint256 idle1) = idleBalances();

        uint256 amount0 = FullMath.mulDiv(idle0, shares, supply);
        uint256 amount1 = FullMath.mulDiv(idle1, shares, supply);
        if (amount0 != 0) currency0.transfer(recipient, amount0);
        if (amount1 != 0) currency1.transfer(recipient, amount1);

        uint256 liquidityDelta = FullMath.mulDiv(liquidity, shares, supply);
        if (liquidityDelta != 0) {
            BalanceDelta delta = _modifyLiquidity(tickLower, tickUpper, -int256(liquidityDelta));
            uint256 out0 = uint256(uint128(delta.amount0()));
            uint256 out1 = uint256(uint128(delta.amount1()));
            if (out0 != 0) poolManager.take(currency0, recipient, out0);
            if (out1 != 0) poolManager.take(currency1, recipient, out1);
            amount0 += out0;
            amount1 += out1;
        }
        return abi.encode(amount0, amount1);
    }

    /// @dev Removes the whole position, then puts as much of the vault's two balances as the pool's
    /// current price allows into the new range. What does not fit stays idle. Only the net of the
    /// removal and the addition moves between the PoolManager and this contract.
    function _onRebalance(bytes memory args) internal returns (bytes memory) {
        (int24 newLower, int24 newUpper) = abi.decode(args, (int24, int24));

        int256 net0;
        int256 net1;
        uint128 liquidity = positionLiquidity();
        if (liquidity != 0) {
            // Includes the fees the position earned.
            BalanceDelta removed = _modifyLiquidity(tickLower, tickUpper, -int256(uint256(liquidity)));
            net0 = removed.amount0();
            net1 = removed.amount1();
        }

        tickLower = newLower;
        tickUpper = newUpper;

        (uint256 idle0, uint256 idle1) = idleBalances();
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        uint128 newLiquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(newLower),
            TickMath.getSqrtPriceAtTick(newUpper),
            idle0 + uint256(net0),
            idle1 + uint256(net1)
        );
        if (newLiquidity != 0) {
            BalanceDelta added = _modifyLiquidity(newLower, newUpper, int256(uint256(newLiquidity)));
            net0 += added.amount0();
            net1 += added.amount1();
        }

        _resolve(currency0, net0);
        _resolve(currency1, net1);
        return abi.encode(sqrtPriceX96, newLiquidity);
    }

    //------------//
    // Internals  //
    //------------//

    function _modifyLiquidity(int24 lower, int24 upper, int256 liquidityDelta) internal returns (BalanceDelta delta) {
        (delta,) =
            poolManager.modifyLiquidity(poolKey(), ModifyLiquidityParams(lower, upper, liquidityDelta, bytes32(0)), "");
    }

    /// @dev Moves the position's accrued fees to the idle balances, so they are shared at the supply
    /// that earned them.
    function _collectFees() internal {
        BalanceDelta fees = _modifyLiquidity(tickLower, tickUpper, 0);
        _resolve(currency0, fees.amount0());
        _resolve(currency1, fees.amount1());
    }

    /// @dev Closes this contract's delta in `currency`: takes what the PoolManager owes it, pays what it owes.
    function _resolve(Currency currency, int256 delta) internal {
        if (delta > 0) {
            poolManager.take(currency, address(this), uint256(delta));
        } else if (delta < 0) {
            poolManager.sync(currency);
            currency.transfer(address(poolManager), uint256(-delta));
            poolManager.settle();
        }
    }

    /// @dev Pays this contract's debt in `currency` with `payer`'s tokens.
    function _settleFrom(Currency currency, address payer, uint256 amount) internal {
        if (amount == 0) return;
        poolManager.sync(currency);
        IERC20(Currency.unwrap(currency)).safeTransferFrom(payer, address(poolManager), amount);
        poolManager.settle();
    }

    function _amountsForLiquidity(uint160 sqrtPriceX96, int24 lower, int24 upper, uint128 liquidity)
        internal
        pure
        returns (uint256 amount0, uint256 amount1)
    {
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(lower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(upper);
        if (sqrtPriceX96 <= sqrtLower) {
            amount0 = FullMath.mulDiv(uint256(liquidity) << 96, sqrtUpper - sqrtLower, uint256(sqrtUpper) * sqrtLower);
        } else if (sqrtPriceX96 < sqrtUpper) {
            amount0 =
                FullMath.mulDiv(uint256(liquidity) << 96, sqrtUpper - sqrtPriceX96, uint256(sqrtUpper) * sqrtPriceX96);
            amount1 = FullMath.mulDiv(liquidity, sqrtPriceX96 - sqrtLower, 1 << 96);
        } else {
            amount1 = FullMath.mulDiv(liquidity, sqrtUpper - sqrtLower, 1 << 96);
        }
    }
}
