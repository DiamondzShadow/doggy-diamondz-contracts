// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {BondParams, BondConfig} from "./BondTypes.sol";
import {ProjectBond} from "./ProjectBond.sol";
import {ILockzFactory, ISafeThreshold} from "./interfaces/IBondDeps.sol";

/// @title Doggy Diamondz Bonds: factory
/// @notice Opens one {ProjectBond} clone per bond, with the parameters the Doggy Diamondz listing signer approved after
///         the off-chain token checks (Scam Mercenary, pool depth, a real Safe). Enforces the hard limits on-chain.
///         Holds the Lockz fee exemption, so it is the one that creates each bond's liquidity lock.
///         Admin = the chain Safe. It sets fees (capped), recipients, the signer and the earning bond. It has no power
///         over tokens or dollars held by any bond.
/// @custom:security-contact di0zchain@diamondzshadow.net
contract ProjectBondFactory is AccessControl, EIP712 {
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant KEEPER_ROLE = keccak256("KEEPER_ROLE");

    uint256 internal constant BPS = 10_000;
    uint256 public constant MAX_FEE_BPS = 500;
    uint256 public constant MAX_SUPPLY_BPS = 500; // a bond sells at most 5% of supply
    uint256 public constant MIN_RELEASE = 14 days;
    uint256 public constant MAX_RELEASE = 365 days;
    uint256 public constant MIN_DURATION = 3 days;
    uint256 public constant MAX_DURATION = 30 days;
    uint256 public constant MIN_LOCK = 30 days;
    uint256 public constant MAX_LOCK = 5 * 365 days;
    uint256 public constant MAX_DECAY_BPS_PER_DAY = 100;
    uint256 public constant MAX_BUMP_BPS = 5_000;
    uint256 public constant MIN_SAFE_THRESHOLD = 2;
    uint256 public constant MIN_MAX_DISCOUNT_BPS = 100; // 1%
    uint256 public constant MAX_MAX_DISCOUNT_BPS = 2_000; // 20%

    bytes32 public constant OPEN_TYPEHASH = keccak256(
        "Open(address token,address project,uint128 capacity,uint128 poolSide,uint128 walletCap,uint256 startPrice,uint256 floorPrice,uint16 decayBpsPerDay,uint16 bumpBps,uint16 lpBps,uint16 earnBps,uint32 release,uint32 duration,uint32 lockDuration,uint64 earnTerm,uint24 poolFee,int24 tickSpacing,uint16 maxDiscountBps,uint16 maxPerHourBps,address hooks,bytes32 configHash,uint256 nonce,uint256 deadline)"
    );

    address public immutable implementation;
    address public immutable QUOTE;
    address public immutable POOL_MANAGER;
    address public immutable POSM;
    address public immutable PERMIT2;
    ILockzFactory public immutable LOCKZ;

    address public listingSigner;
    address public earnBond;
    address public feeSafe;
    address public feeBuyback;
    uint16 public feeSafeBps;
    uint16 public feeBuybackBps;
    uint128 public minBuy;

    struct Ref {
        uint192 price; // quote raw units per whole token × 1e18: the keeper's latest median of the pool
        uint64 updatedAt;
        uint192 hCur; // highest post in the current clock hour (`bucket`)
        uint64 bucket; // block.timestamp / 1 hour of hCur
        uint192 hPrev; // highest post in the hour before `bucket`
    }

    /// @notice The reference looks back over the current and previous clock hours (always at least an hour), so
    ///         dragging the median down can't cheapen a bond quickly, and there's no fixed reset to time a drag to.
    uint256 public constant BUCKET = 1 hours;

    mapping(address token => Ref) public refPrice;
    mapping(address token => address bond) public openBond;
    /// @notice v4 hooks a bond's pool may use besides none: only ones we wrote and know (Doggy Diamondz Launch).
    mapping(address hook => bool) public allowedHook;
    mapping(address => bool) public isBond;
    mapping(uint256 => bool) public nonceUsed;
    address[] public allBonds;

    event BondOpened(address indexed bond, address indexed token, address indexed project, uint256 capacity, uint256 poolSide);
    event BondClosed(address indexed bond, address indexed token);
    event PositionLocked(address indexed bond, uint256 indexed positionId, address lock, address owner, uint64 unlockTime);
    event ListingSignerSet(address signer);
    event EarnBondSet(address bond);
    event FeesSet(uint16 safeBps, uint16 buybackBps);
    event FeeRecipientsSet(address safe, address buyback);
    event MinBuySet(uint128 amount);
    event RefPricePosted(address indexed token, uint256 price, address indexed by);
    event RefHighCleared(address indexed token);
    event HookAllowed(address indexed hook, bool allowed);

    error ZeroAddress();
    error NotProject();
    error Expired();
    error NonceUsed();
    error BadSignature();
    error BadParams(string why);
    error NotSafe();
    error AlreadyOpen(address bond);
    error TransferTaxed(uint256 sent, uint256 received);
    error NotBond();
    error FeeTooHigh();
    error UnexpectedNFT();

    constructor(
        address admin,
        address quote,
        address poolManager,
        address posm,
        address permit2,
        address lockz,
        address signer,
        address feeSafe_,
        address feeBuyback_,
        uint16 feeSafeBps_,
        uint16 feeBuybackBps_,
        uint128 minBuy_
    ) EIP712("Doggy Diamondz Bonds", "1") {
        if (
            admin == address(0) || quote == address(0) || poolManager == address(0) || posm == address(0)
                || permit2 == address(0) || lockz == address(0) || signer == address(0) || feeSafe_ == address(0)
                || feeBuyback_ == address(0)
        ) revert ZeroAddress();
        if (uint256(feeSafeBps_) + feeBuybackBps_ > MAX_FEE_BPS) revert FeeTooHigh();
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(PAUSER_ROLE, admin);
        implementation = address(new ProjectBond());
        QUOTE = quote;
        POOL_MANAGER = poolManager;
        POSM = posm;
        PERMIT2 = permit2;
        LOCKZ = ILockzFactory(lockz);
        listingSigner = signer;
        feeSafe = feeSafe_;
        feeBuyback = feeBuyback_;
        feeSafeBps = feeSafeBps_;
        feeBuybackBps = feeBuybackBps_;
        minBuy = minBuy_;
        // Lockz pulls each position from this factory when it creates the lock.
        IERC721(posm).setApprovalForAll(lockz, true);
        emit ListingSignerSet(signer);
        emit FeesSet(feeSafeBps_, feeBuybackBps_);
        emit FeeRecipientsSet(feeSafe_, feeBuyback_);
        emit MinBuySet(minBuy_);
    }

    // ═════════════════ projects ═════════════════

    /// @notice The project's Safe opens a bond with the parameters the listing signer approved, and moves
    ///         `capacity + poolSide` tokens into it (approve this factory first).
    function open(BondParams calldata p, uint256 nonce, uint256 deadline, bytes calldata sig) external returns (address bond) {
        if (msg.sender != p.project) revert NotProject();
        if (block.timestamp > deadline) revert Expired();
        if (nonceUsed[nonce]) revert NonceUsed();
        nonceUsed[nonce] = true;
        if (ECDSA.recover(openDigest(p, nonce, deadline), sig) != listingSigner) revert BadSignature();
        _check(p);
        address existing = openBond[p.token];
        if (existing != address(0)) revert AlreadyOpen(existing);

        bond = Clones.clone(implementation);
        isBond[bond] = true;
        openBond[p.token] = bond;
        allBonds.push(bond);
        ProjectBond(bond).initialize(
            p,
            BondConfig({
                quote: QUOTE,
                poolManager: POOL_MANAGER,
                posm: POSM,
                permit2: PERMIT2,
                earnBond: earnBond,
                feeSafe: feeSafe,
                feeBuyback: feeBuyback,
                feeSafeBps: feeSafeBps,
                feeBuybackBps: feeBuybackBps,
                minBuy: minBuy
            })
        );

        uint256 total = uint256(p.capacity) + p.poolSide;
        IERC20 t = IERC20(p.token);
        uint256 before = t.balanceOf(bond);
        t.safeTransferFrom(p.project, bond, total);
        uint256 received = t.balanceOf(bond) - before;
        if (received != total) revert TransferTaxed(total, received);
        emit BondOpened(bond, p.token, p.project, p.capacity, p.poolSide);
    }

    function openDigest(BondParams calldata p, uint256 nonce, uint256 deadline) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(OPEN_TYPEHASH, p, configHash(), nonce, deadline)));
    }

    /// @notice What every new bond is frozen with. The listing signer signs over it, so if the chain Safe changes a fee,
    ///         a recipient, the earning bond or the minimum buy after signing, the old signature no longer opens a bond.
    function configHash() public view returns (bytes32) {
        return keccak256(abi.encode(earnBond, feeSafe, feeBuyback, feeSafeBps, feeBuybackBps, minBuy));
    }

    // ═════════════════ keeper ═════════════════

    /// @notice The Doggy Diamondz keeper posts a token's reference price (a 30-minute median of its pool). A bond never
    ///         sells more than its `maxDiscountBps` under it. A stolen keeper key can only post a low price (the bond
    ///         falls back to its curve, never under it) or a high one (buys stop); it can't move anyone's funds.
    function postPrice(address token, uint256 price) external onlyRole(KEEPER_ROLE) {
        if (price == 0 || price > type(uint192).max) revert BadParams("price");
        Ref storage r = refPrice[token];
        uint64 b = uint64(block.timestamp / BUCKET);
        if (b != r.bucket) {
            r.hPrev = b == r.bucket + 1 ? r.hCur : 0;
            r.hCur = uint192(price);
            r.bucket = b;
        } else if (price > r.hCur) {
            r.hCur = uint192(price);
        }
        r.price = uint192(price);
        r.updatedAt = uint64(block.timestamp);
        emit RefPricePosted(token, price, msg.sender);
    }

    /// @notice The price a bond protects against: the highest of the latest post and the posts of the current and
    ///         previous clock hours, and when the latest post was made (a bond treats it as stale after MAX_REF_AGE).
    function referenceOf(address token) external view returns (uint256 price, uint64 updatedAt) {
        Ref memory r = refPrice[token];
        uint64 b = uint64(block.timestamp / BUCKET);
        price = r.price;
        if (r.bucket == b) {
            price = Math.max(price, Math.max(r.hCur, r.hPrev));
        } else if (r.bucket + 1 == b) {
            price = Math.max(price, r.hCur); // hCur is now the previous hour's high
        }
        updatedAt = r.updatedAt;
    }

    /// @notice The chain Safe clears a token's hourly highs (e.g. after a pump the keeper's median picked up paused
    ///         buys). The next keeper post sets the reference again.
    function clearHigh(address token) external onlyRole(DEFAULT_ADMIN_ROLE) {
        Ref storage r = refPrice[token];
        r.hCur = 0;
        r.hPrev = 0;
        emit RefHighCleared(token);
    }

    // ═════════════════ bonds only ═════════════════

    function bondClosed(address token) external {
        if (!isBond[msg.sender]) revert NotBond();
        if (openBond[token] == msg.sender) delete openBond[token];
        emit BondClosed(msg.sender, token);
    }

    /// @dev The bond minted `positionId` to this factory in the same transaction; Lockz pulls it into a new lock owned
    ///      by the project. Needs this factory to be fee-exempt on Lockz (set by the chain Safe), since it sends no ETH.
    function lockPosition(uint256 positionId, address owner, uint64 unlockTime) external returns (address lock) {
        if (!isBond[msg.sender]) revert NotBond();
        lock = LOCKZ.createPositionLock(POSM, positionId, owner, unlockTime);
        emit PositionLocked(msg.sender, positionId, lock, owner, unlockTime);
    }

    function onERC721Received(address, address, uint256, bytes calldata) external view returns (bytes4) {
        if (msg.sender != POSM) revert UnexpectedNFT();
        return this.onERC721Received.selector;
    }

    // ═════════════════ admin (chain Safe) ═════════════════

    function setListingSigner(address s) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (s == address(0)) revert ZeroAddress();
        listingSigner = s;
        emit ListingSignerSet(s);
    }

    /// @notice Applies to bonds opened after this. Open bonds keep the fee they opened with.
    function setFees(uint16 safeBps, uint16 buybackBps) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (uint256(safeBps) + buybackBps > MAX_FEE_BPS) revert FeeTooHigh();
        feeSafeBps = safeBps;
        feeBuybackBps = buybackBps;
        emit FeesSet(safeBps, buybackBps);
    }

    function setFeeRecipients(address safe, address buyback) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (safe == address(0) || buyback == address(0)) revert ZeroAddress();
        feeSafe = safe;
        feeBuyback = buyback;
        emit FeeRecipientsSet(safe, buyback);
    }

    /// @notice address(0) turns the earning share off for new bonds (it then goes to the project at close).
    function setEarnBond(address b) external onlyRole(DEFAULT_ADMIN_ROLE) {
        earnBond = b;
        emit EarnBondSet(b);
    }

    function setAllowedHook(address hook, bool allowed) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (hook == address(0)) revert ZeroAddress();
        allowedHook[hook] = allowed;
        emit HookAllowed(hook, allowed);
    }

    function setMinBuy(uint128 m) external onlyRole(DEFAULT_ADMIN_ROLE) {
        minBuy = m;
        emit MinBuySet(m);
    }

    function bondsLength() external view returns (uint256) {
        return allBonds.length;
    }

    // ═════════════════ checks ═════════════════

    function _check(BondParams calldata p) internal view {
        if (p.token == address(0) || p.token == QUOTE) revert BadParams("token");
        if (IERC20Metadata(p.token).decimals() > 18) revert BadParams("decimals");
        if (p.project.code.length == 0) revert NotSafe();
        try ISafeThreshold(p.project).getThreshold() returns (uint256 th) {
            if (th < MIN_SAFE_THRESHOLD) revert NotSafe();
        } catch {
            revert NotSafe();
        }
        if (p.capacity == 0 || uint256(p.capacity) > (IERC20(p.token).totalSupply() * MAX_SUPPLY_BPS) / BPS) {
            revert BadParams("capacity");
        }
        if (p.walletCap == 0 || p.walletCap > p.capacity / 10) revert BadParams("walletCap");
        if (p.floorPrice == 0 || p.floorPrice > p.startPrice) revert BadParams("price");
        if (p.decayBpsPerDay > MAX_DECAY_BPS_PER_DAY || p.bumpBps > MAX_BUMP_BPS) revert BadParams("curve");
        if (p.release < MIN_RELEASE || p.release > MAX_RELEASE) revert BadParams("release");
        if (p.duration < MIN_DURATION || p.duration > MAX_DURATION) revert BadParams("duration");
        if (uint256(p.lpBps) + p.earnBps > BPS) revert BadParams("split");
        if (p.maxDiscountBps < MIN_MAX_DISCOUNT_BPS || p.maxDiscountBps > MAX_MAX_DISCOUNT_BPS) revert BadParams("maxDiscount");
        if (p.maxPerHourBps < 100 || p.maxPerHourBps > BPS) revert BadParams("maxPerHour");
        // every bond prices against its token's pool, so the pool must exist
        (address c0, address c1) = p.token < QUOTE ? (p.token, QUOTE) : (QUOTE, p.token);
        if (p.hooks != address(0) && !allowedHook[p.hooks]) revert BadParams("hooks");
        PoolKey memory key = PoolKey(Currency.wrap(c0), Currency.wrap(c1), p.poolFee, p.tickSpacing, IHooks(p.hooks));
        (uint160 sqrtP,,,) = IPoolManager(POOL_MANAGER).getSlot0(key.toId());
        if (sqrtP == 0) revert BadParams("pool");
        if (p.lpBps != 0) {
            if (p.poolSide == 0) revert BadParams("poolSide");
            if (p.lockDuration < MIN_LOCK || p.lockDuration > MAX_LOCK) revert BadParams("lock");
        } else if (p.poolSide != 0) {
            revert BadParams("poolSide");
        }
        if (p.earnBps != 0 && earnBond == address(0)) revert BadParams("earn");
    }
}
