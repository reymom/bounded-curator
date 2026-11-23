// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@uniswap/v4-periphery/src/utils/BaseHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Position} from "@uniswap/v4-core/src/libraries/Position.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";

import {ICuratedVault} from "./interfaces/ICuratedVault.sol";
import {IPriceReference} from "./interfaces/IPriceReference.sol";
import {PositionLib} from "./libraries/PositionLib.sol";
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
/// - The minimum range width, the number of rebalances per block, the least time between two
///   rebalances and the largest distances from the reference are fixed at deployment, and so is the
///   reference. A signed intent can only be stricter.
/// - An intent may swap part of the inventory between removing and re-adding liquidity. The swap
///   goes to the venue behind the reference that quotes the exact size best, or to the next best
///   when that one does not fill, never to this pool, and must deliver the filling venue's quote
///   less a shortfall the curator signs and the deployment caps.
/// - Shares are priced on the position and on the idle balances the vault accounts for itself.
///   Tokens sent to it change nothing.
/// - The owner replaces the curator only after `curatorDelay`.
///
/// @dev Hook permissions: `beforeInitialize` (binds the one pool, initialised by this contract) and
/// `beforeAddLiquidity` (this contract is the pool's only liquidity provider). No return-delta flags.
contract CuratedVaultHook is BaseHook, ERC20, EIP712, IUnlockCallback, ICuratedVault {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    //--------//
    // Types  //
    //--------//

    /// @notice Deployment parameters.
    /// @param priceReference The price reference. Its base and quote tokens must be the pool's two currencies.
    /// @param owner Initialises the pool and replaces the curator, after `curatorDelay`.
    /// @param curator Signer of rebalance intents. An EOA or an ERC-1271 contract.
    /// @param curatorDelay Seconds between the owner naming a new curator and that curator being
    /// able to take over. Depositors who do not want the new one have that long to withdraw.
    /// @param minRangeWidth Smallest `tickUpper - tickLower` a position may have.
    /// @param maxRebalancesPerBlock Largest number of rebalances executed in one block.
    /// @param minRebalanceInterval Least number of seconds between two executed rebalances, zero for
    /// none. With `swapLossCeilingBps` it bounds what the curator's key can make the vault give up
    /// in swaps per day.
    /// @param deviationCeilingBps Largest distance between a new range's centre and the reference.
    /// @param poolDeviationCeilingBps Largest distance between the pool's price and the reference at
    /// which a rebalance executes, whatever range it asks for. No larger than the pool's fee: a
    /// price pushed further than the fee from the reference can be traded back at a profit through
    /// whatever liquidity a rebalance places in between, and the more it concentrates the more
    /// that pays. And no larger than `insideMarginBps`, so that a pool price within it is inside
    /// any `Inside` range.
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
        uint32 curatorDelay;
        int24 minRangeWidth;
        uint32 maxRebalancesPerBlock;
        uint32 minRebalanceInterval;
        uint16 deviationCeilingBps;
        uint16 poolDeviationCeilingBps;
        uint16 insideMarginBps;
        uint16 shortfallCeilingBps;
        uint16 swapLossCeilingBps;
        uint8 minSwapQuotes;
    }

    //------------//
    // Constants  //
    //------------//

    bytes32 public constant REBALANCE_INTENT_TYPEHASH = keccak256(
        "RebalanceIntent(int24 tickLower,int24 tickUpper,uint8 boundMode,uint16 maxDeviationBps,bool swapZeroForOne,uint256 swapAmountIn,uint16 maxShortfallBps,uint48 deadline,uint256 nonce)"
    );
    /// @notice Shares locked forever by the first deposit, so the supply never returns to zero.
    uint256 public constant MINIMUM_SHARES = PositionLib.MINIMUM_SHARES;
    /// @notice Smallest deposit that may start an empty vault.
    uint256 public constant MINIMUM_FIRST_DEPOSIT = PositionLib.MINIMUM_FIRST_DEPOSIT;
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
    uint32 public immutable curatorDelay;
    int24 public immutable minRangeWidth;
    uint32 public immutable maxRebalancesPerBlock;
    uint32 public immutable minRebalanceInterval;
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
    /// @notice The curator the owner has named to replace the current one, zero when none.
    address public pendingCurator;
    /// @notice The timestamp from which `pendingCurator` can take over.
    uint64 public pendingCuratorFrom;
    /// @notice The nonce the next executable intent must carry.
    uint256 public nonce;
    /// @dev The range of the vault's position and the idle balances it accounts for.
    PositionLib.State internal _position;
    bool public initialized;
    uint64 internal _lastRebalanceBlock;
    uint32 internal _rebalancesInBlock;
    uint64 internal _lastRebalanceTime;
    /// @notice The block in which `Refused` was last emitted for an intent.
    mapping(bytes32 intentHash => uint256) public lastRefusedBlock;
    /// @notice The most shares that can exist after a deposit; zero means no cap. A guarded launch:
    /// it bounds what an unaudited vault can hold, and it never stops a withdrawal.
    uint256 public shareCap;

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
    /// @notice The inventory swap of an executed rebalance. Emitted by `RebalanceLib`, as the vault.
    /// @param venue The venue that filled it.
    /// @param quote That venue's exact-size quote when the intent was checked.
    /// @param floor The least it had to deliver.
    event InventorySwapped(
        bytes32 indexed intentHash,
        address indexed venue,
        bool zeroForOne,
        uint256 amountIn,
        uint256 amountOut,
        uint256 quote,
        uint256 floor
    );
    /// @notice A validly signed intent was submitted through `tryRebalance`, the reference was read
    /// for it, and it was not executed. Emitted at most once per intent and block.
    /// @param refMid Reference mid at the refusal, zero when there was none.
    event Refused(bytes32 indexed intentHash, Refusal reason, uint256 refMid);
    event CuratorSet(address indexed previousCurator, address indexed newCurator);
    /// @notice The owner named `newCurator` (zero: withdrew the name) to take over from `from`.
    event CuratorProposed(address indexed newCurator, uint256 from);
    event NonceInvalidated(uint256 newNonce);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event ShareCapSet(uint256 shareCap);

    //---------//
    // Errors  //
    //---------//

    error NotOwner();
    error NotCurator();
    error CuratorNotDue();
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
    error MinAmountNotMet(uint256 amount0, uint256 amount1);
    error InvalidSignature();
    error InvalidNonce(uint256 expected);
    error RebalanceRefused(Refusal reason);
    error OnlySelf();
    error ShareCapExceeded(uint256 shareCap);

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
                || p.deviationCeilingBps > BPS || p.insideMarginBps > BPS
                // The pool's fee is in hundredths of a basis point.
                || uint256(p.poolDeviationCeilingBps) * 100 > p.fee || p.poolDeviationCeilingBps > p.insideMarginBps
                || p.shortfallCeilingBps > BPS || p.swapLossCeilingBps > BPS
                || p.swapLossCeilingBps < p.shortfallCeilingBps || p.minSwapQuotes == 0
        ) {
            revert InvalidCaps();
        }

        priceReference = p.priceReference;
        baseIsCurrency0 = base == token0;
        currency0 = p.currency0;
        currency1 = p.currency1;
        fee = p.fee;
        tickSpacing = p.tickSpacing;
        curatorDelay = p.curatorDelay;
        poolId = PoolKey(p.currency0, p.currency1, p.fee, p.tickSpacing, this).toId();
        minRangeWidth = p.minRangeWidth;
        maxRebalancesPerBlock = p.maxRebalancesPerBlock;
        minRebalanceInterval = p.minRebalanceInterval;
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

    function getHookPermissions() public pure virtual override returns (Hooks.Permissions memory permissions) {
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
        (_position.tickLower, _position.tickUpper) = (tickLower_, tickUpper_);
        poolManager.initialize(poolKey(), sqrtPriceX96);
    }

    /// @notice Names the curator that will replace the current one once `curatorDelay` has passed.
    /// Naming another restarts the wait; the zero address withdraws the name.
    function proposeCurator(address newCurator) external onlyOwner {
        pendingCurator = newCurator;
        pendingCuratorFrom = uint64(block.timestamp) + curatorDelay;
        emit CuratorProposed(newCurator, pendingCuratorFrom);
    }

    /// @notice Makes the named curator the curator, once its wait is over. Anyone can call it.
    function appointCurator() external {
        address newCurator = pendingCurator;
        if (newCurator == address(0) || block.timestamp < pendingCuratorFrom) revert CuratorNotDue();
        pendingCurator = address(0);
        emit CuratorSet(curator, newCurator);
        curator = newCurator;
        // Intents signed by the previous curator for the current nonce are void for the new one
        // anyway; the bump keeps the nonce a per-curator sequence.
        emit NonceInvalidated(++nonce);
    }

    /// @notice Sets the most shares that can exist after a deposit; zero lifts the cap.
    function setShareCap(uint256 shareCap_) external onlyOwner {
        shareCap = shareCap_;
        emit ShareCapSet(shareCap_);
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

    /// @notice Lower tick of the vault's position.
    function tickLower() public view returns (int24) {
        return _position.tickLower;
    }

    /// @notice Upper tick of the vault's position.
    function tickUpper() public view returns (int24) {
        return _position.tickUpper;
    }

    /// @notice Liquidity of the vault's position.
    function positionLiquidity() public view returns (uint128) {
        return poolManager.getPositionLiquidity(
            poolId, Position.calculatePositionKey(address(this), _position.tickLower, _position.tickUpper, bytes32(0))
        );
    }

    /// @notice Tokens the vault holds outside the position, by its own account: what deposits paid
    /// towards them, collected fees, what a rebalance left over or swapped for. Tokens sent to the
    /// vault by anything else are not in it and are not shared out.
    function idleBalances() public view returns (uint256 idle0, uint256 idle1) {
        return (_position.idle0, _position.idle1);
    }

    /// @notice The vault's tokens at the pool's current price: the position's principal plus idle
    /// balances. Fees not yet collected are not counted.
    function totalAssets() external view returns (uint256 amount0, uint256 amount1) {
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        return _totalAssets(sqrtPriceX96);
    }

    function _totalAssets(uint160 sqrtPriceX96) internal view returns (uint256 amount0, uint256 amount1) {
        (amount0, amount1) = PositionLib.amountsForLiquidity(
            sqrtPriceX96, _position.tickLower, _position.tickUpper, positionLiquidity()
        );
        amount0 += _position.idle0;
        amount1 += _position.idle1;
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
        uint256 cap = shareCap;
        if (cap != 0 && totalSupply() + shares > cap) revert ShareCapExceeded(cap);

        bytes memory result = poolManager.unlock(
            abi.encode(PositionLib.Action.Deposit, abi.encode(msg.sender, shares, amount0Max, amount1Max))
        );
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

        bytes memory result =
            poolManager.unlock(abi.encode(PositionLib.Action.Withdraw, abi.encode(recipient, shares, supply)));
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
    /// @dev Still reverts for anything that is not the curator's current intent (signature, nonce),
    /// and for what is wrong with it before the reference is read (expired, an invalid or too
    /// narrow range, a swap larger than the inventory, the block's rebalances used up, too soon after
    /// the last one). The record holds what the reference, the pool and the venues said in a block,
    /// once per intent and block.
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
    function executeIntent(RebalanceIntent calldata intent, bytes memory result) external {
        if (msg.sender != address(this)) revert OnlySelf();
        _move(intent, abi.decode(result, (Check)));
    }

    /// @inheritdoc ICuratedVault
    function swapAttempt(address venue, bool zeroForOne, uint256 amountIn, uint256 floor, uint160 refSqrtPriceX96)
        external
        returns (uint256)
    {
        if (msg.sender != address(this)) revert OnlySelf();
        return RebalanceLib.swap(venue, zeroForOne, amountIn, floor, refSqrtPriceX96, _limits());
    }

    /// @dev Signature and nonce first (revert), then the rate limit, then the library's checks.
    function _check(RebalanceIntent calldata intent, bytes calldata signature) internal returns (Check memory result) {
        if (!initialized) revert NotInitialized();
        bytes32 intentHash = hashIntent(intent);
        if (!RebalanceLib.isValidSignature(curator, intentHash, signature)) revert InvalidSignature();
        if (intent.nonce != nonce) revert InvalidNonce(nonce);

        if (
            (_lastRebalanceBlock == block.number && _rebalancesInBlock >= maxRebalancesPerBlock)
                || (_lastRebalanceTime != 0 && block.timestamp < uint256(_lastRebalanceTime) + minRebalanceInterval)
        ) {
            result.refusal = Refusal.RateLimited;
        } else {
            RebalanceLib.PoolState memory pool;
            (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
            (pool.available0, pool.available1) = _totalAssets(sqrtPriceX96);
            result = RebalanceLib.check(intent, _limits(), pool);
        }
        result.intentHash = intentHash;
        // Found before the reference was read: nothing about this block to record.
        if (result.refusal != Refusal.None && result.refusal < Refusal.NoReference) {
            revert RebalanceRefused(result.refusal);
        }
    }

    function _limits() internal view returns (RebalanceLib.Limits memory) {
        return RebalanceLib.Limits({
            manager: poolManager,
            poolId: poolId,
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
        try this.executeIntent(intent, abi.encode(result)) {}
        catch (bytes memory reason) {
            bytes4 selector = bytes4(reason);
            result.refusal = selector == SwapShortfall.selector
                ? Refusal.SwapBelowFloor
                : selector == PoolPriceMoved.selector ? Refusal.PoolPriceMoved : Refusal.SwapFailed;
        }
    }

    /// @dev Removes the whole position, swaps if the intent says so, and puts as much of the two
    /// balances as the pool's current price allows into the new range. What does not fit stays idle.
    /// The venue is called between the two unlocks, with the vault's tokens in the vault and no
    /// balance open at the PoolManager.
    function _move(RebalanceIntent calldata intent, Check memory result) internal {
        ++nonce;
        if (_lastRebalanceBlock == block.number) {
            ++_rebalancesInBlock;
        } else {
            _lastRebalanceBlock = uint64(block.number);
            _rebalancesInBlock = 1;
            _lastRebalanceTime = uint64(block.timestamp);
        }

        poolManager.unlock(abi.encode(PositionLib.Action.Remove, ""));

        if (intent.swapAmountIn != 0) RebalanceLib.swapAny(intent, result, _position);

        (_position.tickLower, _position.tickUpper) = (intent.tickLower, intent.tickUpper);
        (uint160 sqrtPriceX96, uint128 liquidity) =
            abi.decode(poolManager.unlock(abi.encode(PositionLib.Action.Add, "")), (uint160, uint128));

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

    /// @dev Everything the vault does inside the lock is in `PositionLib`, which runs as the vault.
    function unlockCallback(bytes calldata data) external virtual onlyPoolManager returns (bytes memory) {
        return PositionLib.callback(_position, poolManager, poolKey(), totalSupply(), data);
    }
}
