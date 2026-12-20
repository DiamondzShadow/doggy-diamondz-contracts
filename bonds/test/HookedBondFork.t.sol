// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ProjectBondFactory} from "../src/ProjectBondFactory.sol";
import {ProjectBond} from "../src/ProjectBond.sol";
import {BondParams} from "../src/BondTypes.sol";
import {MockToken} from "./Mocks.sol";

interface ILaunchFeeHook {
    function register(PoolKey calldata key, address curve, address initializer) external;
}

interface ILockzFee {
    function setFeeExempt(address account, bool exempt) external;
}

/// Arbitrum fork: a bond on a Doggy Diamondz Launch pool (the real LaunchFeeHook), the way a graduated launch
/// token would list. Run: ARB_RPC=… forge test --match-path test/HookedBondFork.t.sol
contract HookedBondForkTest is Test {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant PM = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    address constant POSM = 0xd88F38F930b7952f2DB2432Cb002E7abbF3dD869;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant LOCKZ = 0x492ECCaD3FA51d0B0725A25F0DD8d26535d61455;
    address constant ARB_SAFE = 0x18b2b2ce7d05Bfe0883Ff874ba0C536A89D07363;
    address constant SEEDER = 0x99333EF0cD07671990f7e56032A41E4494a077B2;
    address constant HOOK = 0xd2B98AfbEee1c547933BD0Df9B9f416CD77D6044; // LaunchFeeHook, Arbitrum
    address constant GRADUATOR = 0x35c40858E6a9F4bce7DEa16bdFB022F0Db13DfEb; // holds REGISTRAR_ROLE on the hook

    ProjectBondFactory f;
    MockToken tok;
    uint256 signerPk = 0x5D3;
    address keeper = makeAddr("keeper");
    uint256 spot0 = 0.01e6 * 1e18; // $0.01 per token, in USDC raw × 1e18 per whole token

    function setUp() public {
        string memory rpc = vm.envOr("ARB_RPC", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        f = new ProjectBondFactory(
            ARB_SAFE, USDC, PM, POSM, PERMIT2, LOCKZ, vm.addr(signerPk), ARB_SAFE, SEEDER, 200, 50, 5e6
        );
        vm.startPrank(ARB_SAFE);
        ILockzFee(LOCKZ).setFeeExempt(address(f), true);
        f.grantRole(f.KEEPER_ROLE(), keeper);
        vm.stopPrank();

        // a graduated launch: the token's pool on the Launch hook, created by its initializer
        tok = new MockToken("Launch Token", "LT", 18);
        deal(address(tok), address(0xDEAD), 1_000_000_000e18, true); // a launch token's 1B supply
        PoolKey memory key = _key();
        vm.prank(GRADUATOR);
        ILaunchFeeHook(HOOK).register(key, address(0xCAFE), address(this));
        IPoolManager(PM).initialize(key, _sqrtFor(spot0));
        assertApproxEqRel(_spot(), spot0, 1e12, "pool priced at $0.01");
    }

    function _tokenIs0() internal view returns (bool) {
        return address(tok) < USDC;
    }

    function _key() internal view returns (PoolKey memory) {
        (address c0, address c1) = _tokenIs0() ? (address(tok), USDC) : (USDC, address(tok));
        return PoolKey(Currency.wrap(c0), Currency.wrap(c1), 3000, 60, IHooks(HOOK));
    }

    function _sqrtFor(uint256 price) internal view returns (uint160) {
        uint256 x = _tokenIs0() ? Math.mulDiv(price, uint256(1) << 192, 1e36) : Math.mulDiv(1e36, uint256(1) << 192, price);
        return uint160(Math.sqrt(x));
    }

    function _spot() internal view returns (uint256) {
        (uint160 s,,,) = IPoolManager(PM).getSlot0(_key().toId());
        uint256 p = Math.mulDiv(Math.mulDiv(s, s, 1 << 96), 1e36, 1 << 96);
        return _tokenIs0() ? p : Math.mulDiv(1e36, 1e36, p);
    }

    function _params(address hooks) internal view returns (BondParams memory) {
        uint256 start = (spot0 * 95) / 100;
        return BondParams({
            token: address(tok),
            project: ARB_SAFE,
            capacity: 750_000e18,
            poolSide: 500_000e18,
            walletCap: 75_000e18,
            startPrice: start,
            floorPrice: (start * 85) / 95,
            decayBpsPerDay: 20,
            bumpBps: 500,
            lpBps: 6000,
            earnBps: 0,
            release: 30 days,
            duration: 11 days,
            lockDuration: 365 days,
            earnTerm: 0,
            poolFee: 3000,
            tickSpacing: 60,
            maxDiscountBps: 800,
            maxPerHourBps: 10_000,
            hooks: hooks
        });
    }

    function _open(BondParams memory p) internal returns (ProjectBond b) {
        uint256 dl = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, f.openDigest(p, 1, dl));
        deal(address(tok), ARB_SAFE, 1_250_000e18, true);
        vm.startPrank(ARB_SAFE);
        IERC20(address(tok)).approve(address(f), type(uint256).max);
        b = ProjectBond(f.open(p, 1, dl, abi.encodePacked(r, s, v)));
        vm.stopPrank();
    }

    function test_fork_hookMustBeAllowed() public {
        BondParams memory p = _params(HOOK);
        uint256 dl = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, f.openDigest(p, 1, dl));
        deal(address(tok), ARB_SAFE, 1_250_000e18, true);
        vm.startPrank(ARB_SAFE);
        IERC20(address(tok)).approve(address(f), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(ProjectBondFactory.BadParams.selector, "hooks"));
        f.open(p, 1, dl, abi.encodePacked(r, s, v));
        vm.stopPrank();
        vm.prank(address(0xBAD));
        vm.expectRevert();
        f.setAllowedHook(HOOK, true); // only the chain Safe allows a hook
    }

    function test_fork_launchPoolBond_fullCycle() public {
        vm.prank(ARB_SAFE);
        f.setAllowedHook(HOOK, true);
        ProjectBond b = _open(_params(HOOK));
        assertApproxEqRel(b.spotPrice(), spot0, 1e12, "the bond reads the hooked pool");

        vm.prank(keeper);
        f.postPrice(address(tok), spot0);
        for (uint256 i; i < 6; ++i) {
            address u = address(uint160(0xB000 + i));
            deal(USDC, u, 400e6);
            vm.startPrank(u);
            IERC20(USDC).approve(address(b), 400e6);
            b.buy(400e6, 0, u);
            vm.stopPrank();
        }
        vm.warp(block.timestamp + 11 days);
        b.close();

        uint256 lp = b.lpQuote();
        (uint160 sq,,,) = IPoolManager(PM).getSlot0(_key().toId());
        vm.prank(keeper);
        (uint256 positionId, address lock) =
            b.lockLiquidity(uint160((uint256(sq) * 995) / 1000), uint160((uint256(sq) * 1005) / 1000), 0, (lp * 99) / 100, block.timestamp);

        // Lockz takes no hooked positions, so the bond holds it until the lock ends
        assertEq(lock, address(b));
        assertEq(IERC721(POSM).ownerOf(positionId), address(b), "the bond holds the position");
        assertEq(b.heldPositionId(), positionId);
        assertEq(b.heldUntil(), uint64(block.timestamp + 365 days));
        assertEq(IERC20(address(tok)).balanceOf(address(b)), b.sold(), "only what buyers are owed is left");
        assertEq(IERC20(USDC).balanceOf(address(b)), b.refundPool(), "any unused dollars are for buyers");

        vm.prank(address(0xBAD));
        vm.expectRevert(ProjectBond.NotProject.selector);
        b.releaseHeldPosition();
        vm.prank(ARB_SAFE);
        vm.expectPartialRevert(ProjectBond.StillLocked.selector);
        b.releaseHeldPosition();

        vm.warp(block.timestamp + 365 days);
        vm.prank(ARB_SAFE);
        b.releaseHeldPosition();
        assertEq(IERC721(POSM).ownerOf(positionId), ARB_SAFE, "the project gets it after the lock");

        vm.prank(address(uint160(0xB000)));
        b.claim(1);
        assertGt(IERC20(address(tok)).balanceOf(address(uint160(0xB000))), 0);
    }
}
