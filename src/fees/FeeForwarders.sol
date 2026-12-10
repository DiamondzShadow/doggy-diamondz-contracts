// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {DutchSales} from "./DutchSales.sol";

interface ITokenMessengerV2 {
    function depositForBurn(
        uint256 amount,
        uint32 destinationDomain,
        bytes32 mintRecipient,
        address burnToken,
        bytes32 destinationCaller,
        uint256 maxFee,
        uint32 minFinalityThreshold
    ) external;
}

interface IAcrossSpokePool {
    function depositV3(
        address depositor,
        address recipient,
        address inputToken,
        address outputToken,
        uint256 inputAmount,
        uint256 outputAmount,
        uint256 destinationChainId,
        address exclusiveRelayer,
        uint32 quoteTimestamp,
        uint32 fillDeadline,
        uint32 exclusivityDeadline,
        bytes calldata message
    ) external payable;
}

/// @title CctpFeeForwarder
/// @notice On every non-Arbitrum chain that has Circle CCTP V2 (Polygon, HyperEVM, Base, Arc, …):
///         harvest fee shares → Dutch-auction fee tokens to USDC → burn the USDC with CCTP V2 and
///         mint it to the **SdmSeederV4 on Arbitrum**. The destination is immutable, so `forward` is
///         permissionless: anyone (or a CRE workflow) can push accumulated fees home.
/// @dev Uses CCTP *Standard* transfer (finality threshold 2000, maxFee 0): no fee, ~15–20 min.
contract CctpFeeForwarder is DutchSales {
    using SafeERC20 for IERC20;

    bytes32 public constant FORWARDER_ROLE = keccak256("FORWARDER_ROLE");
    uint32 public constant STANDARD_FINALITY = 2000;
    uint32 public constant ARBITRUM_DOMAIN = 3;

    ITokenMessengerV2 public immutable MESSENGER;
    bytes32 public immutable SEEDER; // SdmSeederV4 on Arbitrum, as CCTP bytes32
    uint256 public minForward;

    event Forwarded(uint256 amount, bytes32 seeder);
    event MinForwardSet(uint256 amount);

    error BelowMinimum(uint256 amount, uint256 min);

    constructor(address admin, address usdc, address oracle_, address messenger, address arbSeeder, uint256 minForward_)
        DutchSales(admin, usdc, oracle_)
    {
        if (messenger == address(0) || arbSeeder == address(0)) revert ZeroAddress();
        MESSENGER = ITokenMessengerV2(messenger);
        SEEDER = bytes32(uint256(uint160(arbSeeder)));
        minForward = minForward_;
        IERC20(usdc).forceApprove(messenger, type(uint256).max);
    }

    function _operatorRole() internal pure override returns (bytes32) {
        return FORWARDER_ROLE;
    }

    /// @notice Burn all USDC held here and mint it to the Arbitrum SdmSeederV4. Permissionless.
    function forward() external nonReentrant returns (uint256 amount) {
        amount = IERC20(QUOTE).balanceOf(address(this));
        if (amount == 0 || amount < minForward) revert BelowMinimum(amount, minForward);
        MESSENGER.depositForBurn(amount, ARBITRUM_DOMAIN, SEEDER, QUOTE, bytes32(0), 0, STANDARD_FINALITY);
        emit Forwarded(amount, SEEDER);
    }

    function setMinForward(uint256 m) external onlyRole(DEFAULT_ADMIN_ROLE) {
        minForward = m;
        emit MinForwardSet(m);
    }
}

/// @title AcrossFeeForwarder
/// @notice For chains WITHOUT CCTP — Robinhood Chain (fees in USDG). Harvest → auction to the local
///         quote (USDG) → Across intent: USDG on this chain → USDC on Arbitrum, recipient fixed to
///         the SdmSeederV4. Output amount is floored on-chain at `input × (1 − maxBridgeFeeBps)`; if no
///         relayer fills by the deadline Across refunds this contract, so funds can only reach the
///         seeder or come back here.
contract AcrossFeeForwarder is DutchSales {
    using SafeERC20 for IERC20;

    bytes32 public constant FORWARDER_ROLE = keccak256("FORWARDER_ROLE");
    uint256 public constant ARBITRUM_CHAIN_ID = 42161;
    uint256 public constant MAX_BRIDGE_FEE_LIMIT_BPS = 100; // hard ceiling 1%

    IAcrossSpokePool public immutable SPOKE;
    address public immutable SEEDER; // SdmSeederV4 on Arbitrum
    address public immutable ARB_USDC;
    uint16 public maxBridgeFeeBps = 30; // 0.30%

    event Forwarded(uint256 inputAmount, uint256 outputAmount, address seeder);
    event MaxBridgeFeeSet(uint16 bps);

    constructor(address admin, address quote, address oracle_, address spoke, address arbSeeder, address arbUsdc)
        DutchSales(admin, quote, oracle_)
    {
        if (spoke == address(0) || arbSeeder == address(0) || arbUsdc == address(0)) revert ZeroAddress();
        SPOKE = IAcrossSpokePool(spoke);
        SEEDER = arbSeeder;
        ARB_USDC = arbUsdc;
        IERC20(quote).forceApprove(spoke, type(uint256).max);
    }

    function _operatorRole() internal pure override returns (bytes32) {
        return FORWARDER_ROLE;
    }

    /// @param outputAmount what the relayer delivers on Arbitrum (6-dec USDC); must clear the floor.
    /// @param quoteTimestamp / exclusiveRelayer / exclusivityDeadline from Across `suggested-fees`.
    function forward(
        uint256 amount,
        uint256 outputAmount,
        address exclusiveRelayer,
        uint32 quoteTimestamp,
        uint32 exclusivityDeadline,
        uint32 fillWindow
    ) external onlyRole(FORWARDER_ROLE) nonReentrant {
        if (amount == 0 || amount > IERC20(QUOTE).balanceOf(address(this))) revert ZeroAmount();
        // USDG and Arbitrum USDC are both 6-dec dollar stables: floor is a straight bps haircut.
        uint256 floor = Math.mulDiv(amount, BPS - maxBridgeFeeBps, BPS, Math.Rounding.Ceil);
        if (outputAmount < floor || outputAmount > amount) revert Slippage(outputAmount, floor);
        if (fillWindow < 10 minutes || fillWindow > 1 days) revert BadParams();
        SPOKE.depositV3(
            address(this),
            SEEDER,
            QUOTE,
            ARB_USDC,
            amount,
            outputAmount,
            ARBITRUM_CHAIN_ID,
            exclusiveRelayer,
            quoteTimestamp,
            uint32(block.timestamp) + fillWindow,
            exclusivityDeadline,
            ""
        );
        emit Forwarded(amount, outputAmount, SEEDER);
    }

    function setMaxBridgeFee(uint16 bps) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (bps == 0 || bps > MAX_BRIDGE_FEE_LIMIT_BPS) revert BadParams();
        maxBridgeFeeBps = bps;
        emit MaxBridgeFeeSet(bps);
    }
}
