// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@uniswap/v4-periphery/src/utils/BaseHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";

import {ICuratedVault} from "./interfaces/ICuratedVault.sol";
import {IPriceReference} from "./interfaces/IPriceReference.sol";
import {RebalanceLib} from "./libraries/RebalanceLib.sol";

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
/// - An intent may swap part of the inventory between removing and re-adding liquidity. The swap
///   goes to the venue behind the reference that quotes the exact size best, never to this pool,
///   and must deliver that quote less a shortfall the curator signs and the deployment caps.
///
/// @dev Hook permissions: `beforeInitialize` (binds the one pool, initialised by this contract) and
/// `beforeAddLiquidity` (this contract is the pool's only liquidity provider). No return-delta flags.
contract CuratedVaultHook is BaseHook, ERC20, EIP712, IUnlockCallback, ICuratedVault {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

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
    /// which a rebalance executes, whatever range it asks for.
    /// @param insideMarginBps `Inside` bound mode: least distance between the reference and each end
    /// of a new range.
    /// @param shortfallCeilingBps Largest shortfall below the venues' best quote a swap may be signed for.
    /// @param swapLossCeilingBps Largest distance of a swap's floor below the reference mid.
    /// @param minSwapQuotes Least number of venues that must quote a swap's size.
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
        uint16 insideMarginBps;
        uint16 shortfallCeilingBps;
        uint16 swapLossCeilingBps;
        uint8 minSwapQuotes;
    }

    enum Action {
        Deposit,
        Withdraw,
        Remove,
        Add
    }

    //------------//
    // Constants  //
    //------------//

    bytes32 public constant REBALANCE_INTENT_TYPEHASH = keccak256(
        "RebalanceIntent(int24 tickLower,int24 tickUpper,uint8 boundMode,uint16 maxDeviationBps,bool swapZeroForOne,uint256 swapAmountIn,uint16 maxShortfallBps,uint48 deadline,uint256 nonce)"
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
    uint16 public immutable insideMarginBps;
    uint16 public immutable shortfallCeilingBps;
    uint16 public immutable swapLossCeilingBps;
    uint8 public immutable minSwapQuotes;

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
    /// @notice The block in which `Refused` was last emitted for an intent.
    mapping(bytes32 intentHash => uint256) public lastRefusedBlock;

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
    /// @notice The inventory swap of an executed rebalance.
    /// @param venue The venue that filled it.
    /// @param quote The venues' best exact-size quote when the intent was checked.
    /// @param floor The least the swap had to deliver.
    event InventorySwapped(
        bytes32 indexed intentHash,
        address indexed venue,
        bool zeroForOne,
        uint256 amountIn,
        uint256 amountOut,
        uint256 quote,
        uint256 floor
    );
    /// @notice A validly signed intent was submitted through `tryRebalance` and not executed.
    /// Emitted at most once per intent and block.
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
    error OnlySelf();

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
                || p.deviationCeilingBps > BPS || p.poolDeviationCeilingBps > BPS || p.insideMarginBps > BPS
                || p.shortfallCeilingBps > BPS || p.swapLossCeilingBps > BPS
                || p.swapLossCeilingBps < p.shortfallCeilingBps || p.minSwapQuotes == 0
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
        insideMarginBps = p.insideMarginBps;
        shortfallCeilingBps = p.shortfallCeilingBps;
        swapLossCeilingBps = p.swapLossCeilingBps;
        minSwapQuotes = p.minSwapQuotes;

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
        if (RebalanceLib.rangeRefusal(tickLower_, tickUpper_, tickSpacing, minRangeWidth) != Refusal.None) {
            revert InvalidRange();
        }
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
        return _totalAssets(sqrtPriceX96);
    }

    function _totalAssets(uint160 sqrtPriceX96) internal view returns (uint256 amount0, uint256 amount1) {
        (amount0, amount1) = RebalanceLib.amountsForLiquidity(sqrtPriceX96, tickLower, tickUpper, positionLiquidity());
        (uint256 idle0, uint256 idle1) = idleBalances();
        amount0 += idle0;
        amount1 += idle1;
    }

    /// @notice EIP-712 digest the curator signs for `intent`.
    function hashIntent(RebalanceIntent calldata intent) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(REBALANCE_INTENT_TYPEHASH, intent)));
    }

    /// @notice The pool sqrt price that equals a reference mid, zero when it cannot be represented.
    function referenceSqrtPriceX96(uint256 refMid) external view returns (uint160) {
        return RebalanceLib.referenceSqrtPriceX96(refMid, baseIsCurrency0);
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
        Check memory result = _check(intent, signature);
        if (result.refusal == Refusal.None) _execute(intent, result);
        if (result.refusal != Refusal.None) revert RebalanceRefused(result.refusal);
    }

    /// @notice Executes a curator intent, or records why it was refused without reverting.
    /// @dev Still reverts for anything that is not the curator's current intent (signature, nonce):
    /// only what the curator signed belongs in the record.
    function tryRebalance(RebalanceIntent calldata intent, bytes calldata signature)
        external
        nonReentrant
        returns (bool executed, Refusal reason)
    {
        Check memory result = _check(intent, signature);
        if (result.refusal == Refusal.None) _execute(intent, result);
        if (result.refusal == Refusal.None) return (true, Refusal.None);

        // One record per intent and block: resubmitting a refused intent adds nothing to it.
        if (lastRefusedBlock[result.intentHash] != block.number) {
            lastRefusedBlock[result.intentHash] = block.number;
            emit Refused(result.intentHash, result.refusal, result.refMid);
        }
        return (false, result.refusal);
    }

    /// @notice The body of a rebalance that swaps, as a call this contract makes to itself so that a
    /// failed swap undoes the removal of liquidity and can be recorded as a refusal.
    function executeIntent(RebalanceIntent calldata intent, Check calldata result) external {
        if (msg.sender != address(this)) revert OnlySelf();
        _move(intent, result);
    }

    /// @dev Signature and nonce first (revert), then the rate limit, then the library's checks.
    function _check(RebalanceIntent calldata intent, bytes calldata signature) internal returns (Check memory result) {
        if (!initialized) revert NotInitialized();
        bytes32 intentHash = hashIntent(intent);
        if (!RebalanceLib.isValidSignature(curator, intentHash, signature)) revert InvalidSignature();
        if (intent.nonce != nonce) revert InvalidNonce(nonce);

        if (_lastRebalanceBlock == block.number && _rebalancesInBlock >= maxRebalancesPerBlock) {
            result.refusal = Refusal.RateLimited;
        } else {
            RebalanceLib.PoolState memory pool;
            (pool.sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
            (pool.available0, pool.available1) = _totalAssets(pool.sqrtPriceX96);
            result = RebalanceLib.check(intent, _limits(), pool);
        }
        result.intentHash = intentHash;
    }

    function _limits() internal view returns (RebalanceLib.Limits memory) {
        return RebalanceLib.Limits({
            priceReference: priceReference,
            baseIsCurrency0: baseIsCurrency0,
            token0: Currency.unwrap(currency0),
            token1: Currency.unwrap(currency1),
            tickSpacing: tickSpacing,
            minRangeWidth: minRangeWidth,
            deviationCeilingBps: deviationCeilingBps,
            poolDeviationCeilingBps: poolDeviationCeilingBps,
            insideMarginBps: insideMarginBps,
            shortfallCeilingBps: shortfallCeilingBps,
            swapLossCeilingBps: swapLossCeilingBps,
            minSwapQuotes: minSwapQuotes
        });
    }

    /// @dev A rebalance without a swap runs directly. One with a swap runs as a self-call: if the
    /// venue reverts or under-delivers, everything since the checks is undone and the intent is
    /// refused instead.
    function _execute(RebalanceIntent calldata intent, Check memory result) internal {
        if (intent.swapAmountIn == 0) {
            _move(intent, result);
            return;
        }
        try this.executeIntent(intent, result) {}
        catch (bytes memory reason) {
            result.refusal = bytes4(reason) == SwapShortfall.selector ? Refusal.SwapBelowFloor : Refusal.SwapFailed;
        }
    }

    /// @dev Removes the whole position, swaps if the intent says so, and puts as much of the two
    /// balances as the pool's current price allows into the new range. What does not fit stays idle.
    /// The venue is called between the two unlocks, with the vault's tokens in the vault and no
    /// balance open at the PoolManager. Reverts when the pool's price is not the one the checks saw.
    function _move(RebalanceIntent calldata intent, Check memory result) internal {
        ++nonce;
        if (_lastRebalanceBlock == block.number) {
            ++_rebalancesInBlock;
        } else {
            _lastRebalanceBlock = uint64(block.number);
            _rebalancesInBlock = 1;
        }

        poolManager.unlock(abi.encode(Action.Remove, ""));

        if (intent.swapAmountIn != 0) {
            (Currency sold, Currency bought) = intent.swapZeroForOne ? (currency0, currency1) : (currency1, currency0);
            uint256 received = RebalanceLib.swap(
                result.swapVenue, Currency.unwrap(sold), Currency.unwrap(bought), intent.swapAmountIn, result.swapFloor
            );
            emit InventorySwapped(
                result.intentHash,
                result.swapVenue,
                intent.swapZeroForOne,
                intent.swapAmountIn,
                received,
                result.swapQuote,
                result.swapFloor
            );
        }

        tickLower = intent.tickLower;
        tickUpper = intent.tickUpper;
        (uint160 sqrtPriceX96, uint128 liquidity) =
            abi.decode(poolManager.unlock(abi.encode(Action.Add, "")), (uint160, uint128));
        // The reference's venues were called after the pool's price was read, and the swap's venue
        // while the pool held none of the vault's liquidity, when its price moves for nothing.
        if (sqrtPriceX96 != result.poolSqrtPriceX96) revert PoolPriceMoved();

        emit Rebalanced(result.intentHash, result.refMid, result.rangeCentre, result.venuesUsed);
        emit RebalanceDetail(
            result.intentHash,
            intent.tickLower,
            intent.tickUpper,
            result.rangeDeviationBps,
            result.poolDeviationBps,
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
        if (action == Action.Remove) return _onRemove();
        return _onAdd();
    }

    function _onDeposit(bytes memory args) internal returns (bytes memory) {
        (address payer, uint256 shares, uint256 amount0Max, uint256 amount1Max) =
            abi.decode(args, (address, uint256, uint256, uint256));

        (uint256 liquidityDelta, uint256 toIdle0, uint256 toIdle1, bool first) = _depositParts(shares);

        uint256 amount0 = toIdle0;
        uint256 amount1 = toIdle1;
        if (liquidityDelta != 0) {
            // The cast reverts above `type(int128).max`: a deposit only ever adds liquidity, so
            // neither amount of the delta is positive.
            BalanceDelta delta = _modifyLiquidity(tickLower, tickUpper, liquidityDelta.toInt128());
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

        // A vault without shares, or one that holds nothing, starts over: shares are liquidity.
        // Tokens sent to it before the first deposit belong to that deposit's shares.
        uint256 supply = totalSupply();
        first = supply == 0 || (liquidity == 0 && idle0 == 0 && idle1 == 0);
        if (first) {
            if (shares < MINIMUM_FIRST_DEPOSIT) revert FirstDepositTooSmall();
            liquidityDelta = shares;
        } else {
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

    /// @dev Takes the whole position, with the fees it earned, into the vault.
    function _onRemove() internal returns (bytes memory) {
        uint128 liquidity = positionLiquidity();
        if (liquidity != 0) {
            BalanceDelta removed = _modifyLiquidity(tickLower, tickUpper, -int256(uint256(liquidity)));
            _resolve(currency0, removed.amount0());
            _resolve(currency1, removed.amount1());
        }
        return "";
    }

    /// @dev Puts as much of the vault's two balances as the pool's price allows into the current range.
    function _onAdd() internal returns (bytes memory) {
        (uint256 idle0, uint256 idle1) = idleBalances();
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        uint128 liquidity = RebalanceLib.liquidityForAmounts(sqrtPriceX96, tickLower, tickUpper, idle0, idle1);
        if (liquidity != 0) {
            BalanceDelta added = _modifyLiquidity(tickLower, tickUpper, int256(uint256(liquidity)));
            _resolve(currency0, added.amount0());
            _resolve(currency1, added.amount1());
        }
        return abi.encode(sqrtPriceX96, liquidity);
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
}
