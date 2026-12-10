// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {ShadowBasket} from "../src/ShadowBasket.sol";
import {ChainlinkPriceOracle} from "../src/oracle/ChainlinkPriceOracle.sol";
import {PoolPriceFeed} from "../src/oracle/PoolPriceFeed.sol";

/// Every V16 tier in config/tiers.json, built as a real basket on a fork of its chain:
/// register price sources → acquire each sleeve's real tokens (yield vaults via an actual deposit) → seed $1000 at target
/// weights → assert on-chain weights ≈ targets, sum = 100%, gold ≥ floor → in-kind mint + redeem.
///   ARB_RPC=… RH_RPC=… forge test --match-contract TierBasketsFork -vv
/// ⚠️ Robinhood tiers hold Stock Tokens: NOT for US persons (legal gate D.6) — tests prove mechanics only.
contract TierBasketsForkTest is Test {
    string json;
    address safe = makeAddr("safe");
    address user = makeAddr("user");

    function setUp() public {
        json = vm.readFile("config/tiers.json");
    }

    function test_A1() public { _tier(0); }
    function test_A2() public { _tier(1); }
    function test_A3() public { _tier(2); }
    function test_R1() public { _tier(3); }
    function test_R2() public { _tier(4); }
    function test_R3() public { _tier(5); }
    function test_R4() public { _tier(6); }
    function test_H1() public { _tier(7); }
    function test_D1() public { _tier(8); }

    struct Leg { string sym; address token; uint256 bps; uint8 dec; }

    function _tier(uint256 i) internal {
        string memory p = string.concat(".tiers[", vm.toString(i), "]");
        string memory chain = vm.parseJsonString(json, string.concat(p, ".chain"));
        string memory env = keccak256(bytes(chain)) == keccak256("arbitrum") ? "ARB_RPC" : "RH_RPC";
        string memory rpc = vm.envOr(env, string(""));
        if (bytes(rpc).length == 0) {
            // No RPC configured: SKIP loudly. A bare `return` here let every test in
            // this suite report green while asserting nothing against a live chain.
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        string memory id = vm.parseJsonString(json, string.concat(p, ".id"));

        ChainlinkPriceOracle oracle =
            new ChainlinkPriceOracle(safe, keccak256(bytes(chain)) == keccak256("arbitrum") ? 0xFdB631F5EE196F0ed6FAa767959853A9F217697D : address(0));

        // ── legs (skip tokens not yet verified, renormalise) ──
        string[] memory syms = vm.parseJsonKeys(json, string.concat(p, ".weights"));
        Leg[] memory legs = new Leg[](syms.length);
        uint256 n;
        uint256 totalBps;
        uint256 goldBps;
        for (uint256 k; k < syms.length; ++k) {
            string memory c = string.concat(".chains.", chain, ".", syms[k]);
            string memory tokStr = vm.parseJsonString(json, string.concat(c, ".token"));
            uint256 bps = vm.parseJsonUint(json, string.concat(p, ".weights.", syms[k]));
            totalBps += bps;
            if (keccak256(bytes(syms[k])) == keccak256("XAUt0") || keccak256(bytes(syms[k])) == keccak256("GLD")) goldBps += bps;
            if (keccak256(bytes(tokStr)) == keccak256("TBD")) {
                console.log(string.concat("  ", id, ": skipping unverified leg ", syms[k]));
                continue;
            }
            address tok = vm.parseAddress(tokStr);
            legs[n++] = Leg(syms[k], tok, bps, IERC20Metadata(tok).decimals());
            if (keccak256(bytes(vm.parseJsonString(json, string.concat(c, ".kind")))) == keccak256("pool")) {
                _registerPoolFeed(oracle, chain, syms[k], tok);
            } else {
                _registerSource(oracle, chain, syms[k], tok);
            }
        }
        assertEq(totalBps, 10_000, "weights must sum to 100%");
        assertGe(goldBps, vm.parseJsonUint(json, string.concat(p, ".goldFloorBps")), "gold below floor");

        uint256 liveBps;
        for (uint256 k; k < n; ++k) liveBps += legs[k].bps;

        // ── acquire + seed $1000 at (renormalised) target weights ──
        ShadowBasket basket = new ShadowBasket(string.concat("Shadow ", id), id, safe, address(oracle), safe, 200, 200);
        address[] memory toks = new address[](n);
        uint256[] memory amts = new uint256[](n);
        for (uint256 k; k < n; ++k) {
            uint256 usd = (1000e18 * legs[k].bps) / liveBps;
            toks[k] = legs[k].token;
            amts[k] = _acquire(oracle, chain, legs[k], usd, safe);
            vm.prank(safe);
            IERC20(toks[k]).approve(address(basket), type(uint256).max);
        }
        vm.prank(safe);
        basket.seed(toks, amts, 1000e18, safe);

        // ── weights on-chain ≈ targets ──
        uint256 nav = basket.totalValue();
        assertApproxEqRel(nav, 1000e18, 0.01e18, "NAV ~ $1000");
        for (uint256 k; k < n; ++k) {
            uint256 v = oracle.valueOf(toks[k], IERC20(toks[k]).balanceOf(address(basket)));
            uint256 got = (v * 10_000) / nav;
            uint256 want = (legs[k].bps * 10_000) / liveBps;
            assertApproxEqAbs(got, want, 50, string.concat(id, " weight off: ", legs[k].sym));
        }

        // ── in-kind mint + redeem by a user ──
        (address[] memory mt, uint256[] memory need) = basket.previewMint(100e18);
        for (uint256 k; k < mt.length; ++k) {
            uint256 j;
            while (toks[j] != mt[k]) ++j;
            _acquireExact(chain, legs[j], need[k], user);
            vm.prank(user);
            IERC20(mt[k]).approve(address(basket), type(uint256).max);
        }
        vm.prank(user);
        basket.mint(100e18, user, mt, need);
        uint256 shares = basket.balanceOf(user);
        vm.prank(user);
        basket.redeem(shares, user, new uint256[](0), 0);
        assertEq(basket.balanceOf(user), 0);
        console.log(string.concat("  ", id, " ok: legs ", vm.toString(n), ", NAV $"), nav / 1e18);
    }

    function _registerSource(ChainlinkPriceOracle oracle, string memory chain, string memory sym, address tok) internal {
        string memory c = string.concat(".chains.", chain, ".", sym);
        string memory kind = vm.parseJsonString(json, string.concat(c, ".kind"));
        vm.startPrank(safe);
        if (keccak256(bytes(kind)) == keccak256("feed")) {
            if (!oracle.hasPrice(tok)) {
                oracle.setFeed(tok, vm.parseJsonAddress(json, string.concat(c, ".feed")), uint32(vm.parseJsonUint(json, string.concat(c, ".staleness"))));
            }
        } else {
            string memory u = vm.parseJsonString(json, string.concat(c, ".underlying"));
            string memory uc = string.concat(".chains.", chain, ".", u);
            address ut = vm.parseJsonAddress(json, string.concat(uc, ".token"));
            if (!oracle.hasPrice(ut)) {
                oracle.setFeed(ut, vm.parseJsonAddress(json, string.concat(uc, ".feed")), uint32(vm.parseJsonUint(json, string.concat(uc, ".staleness"))));
            }
            oracle.setERC4626(tok);
        }
        vm.stopPrank();
    }

    /// kind "pool" (memes): a PoolPriceFeed over the token's real Uniswap pool, registered like any Chainlink feed.
    function _registerPoolFeed(ChainlinkPriceOracle oracle, string memory chain, string memory sym, address tok) internal {
        string memory c = string.concat(".chains.", chain, ".", sym);
        bool v4 = keccak256(bytes(vm.parseJsonString(json, string.concat(c, ".mode")))) == keccak256("v4");
        string memory qc = string.concat(".chains.", chain, ".", vm.parseJsonString(json, string.concat(c, ".quote")));
        PoolPriceFeed.Config memory cfg = PoolPriceFeed.Config({
            mode: v4 ? PoolPriceFeed.Mode.V4 : PoolPriceFeed.Mode.V3,
            pool: vm.parseJsonAddress(json, string.concat(c, ".pool")),
            poolId: v4 ? vm.parseJsonBytes32(json, string.concat(c, ".poolId")) : bytes32(0),
            baseIsToken0: vm.parseJsonBool(json, string.concat(c, ".baseIsToken0")),
            baseDecimals: IERC20Metadata(tok).decimals(),
            quoteDecimals: uint8(vm.parseJsonUint(json, string.concat(c, ".quoteDecimals"))),
            quoteUsdFeed: vm.parseJsonAddress(json, string.concat(qc, ".feed")),
            quoteStaleness: uint32(vm.parseJsonUint(json, string.concat(qc, ".staleness"))),
            window: uint32(vm.parseJsonUint(json, string.concat(c, ".window"))),
            minLiquidity: uint128(vm.parseUint(vm.parseJsonString(json, string.concat(c, ".minLiquidity")))),
            minPokeInterval: v4 ? uint32(vm.parseJsonUint(json, string.concat(c, ".minPokeInterval"))) : 0,
            minReadings: v4 ? uint8(vm.parseJsonUint(json, string.concat(c, ".minReadings"))) : 0,
            description: string.concat(sym, " / USD")
        });
        PoolPriceFeed feed = new PoolPriceFeed(safe, safe, cfg);
        if (v4) {
            for (uint256 r; r < cfg.minReadings; ++r) {
                if (r > 0) vm.warp(block.timestamp + cfg.minPokeInterval);
                vm.prank(safe);
                feed.poke();
            }
        }
        vm.prank(safe);
        oracle.setFeed(tok, address(feed), uint32(vm.parseJsonUint(json, string.concat(c, ".staleness"))));
    }

    /// Get ~`usd` of the leg into `to`: feed tokens via deal, ERC-4626 sleeves via a real vault deposit.
    function _acquire(ChainlinkPriceOracle oracle, string memory chain, Leg memory l, uint256 usd, address to) internal returns (uint256) {
        uint256 amt = (usd * 10 ** l.dec) / oracle.price(l.token);
        return _acquireExact(chain, l, amt, to);
    }

    function _acquireExact(string memory chain, Leg memory l, uint256 amt, address to) internal returns (uint256) {
        string memory kind = vm.parseJsonString(json, string.concat(".chains.", chain, ".", l.sym, ".kind"));
        if (keccak256(bytes(kind)) != keccak256("erc4626")) {
            deal(l.token, to, IERC20(l.token).balanceOf(to) + amt);
            return amt;
        }
        IERC4626 v = IERC4626(l.token);
        uint256 assets = v.previewMint(amt) + 2;
        address asset = v.asset();
        deal(asset, to, IERC20(asset).balanceOf(to) + assets);
        vm.startPrank(to);
        IERC20(asset).approve(address(v), assets);
        uint256 got = v.deposit(assets, to);
        vm.stopPrank();
        return got < amt ? got : amt;
    }
}
