// Doggy Diamondz Bonds — price keeper. Runs every 5 minutes (Temporal job `bond-price-keeper`).
//
// Each run, for every bond factory (v2: the SDM pilot; v3: buyer refunds + Launch-hook pools), it samples each open
// bond's Uniswap v4 pool price and keeps the last 45 minutes of samples in state.json.
// While the token has an open bond, every 10 minutes it posts the higher of the 20-minute and 5-minute MEDIANS to
// ProjectBondFactory.postPrice (KEEPER_ROLE), never more than 10% under its last post. The factory keeps the 2-hour
// high of the posts; a bond never sells more than its maxDiscountBps under it, pauses buys when the pool sits that far
// under it, and pauses buys if the keeper goes 45 minutes without a post. It also closes ended bonds, runs their liquidity step,
// and on v3, 30 days after a close whose liquidity step never ran, turns the pool share into buyer refunds.
//
// Usage: node --env-file=$HOME/.v16-keeper2.env price-keeper.mjs [--execute]
// Without --execute it samples and prints what it would post, and sends nothing.
import { readFileSync, writeFileSync, existsSync, renameSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { AbiCoder, Contract, JsonRpcProvider, Wallet, keccak256 } from "ethers";

const HERE = dirname(fileURLToPath(import.meta.url));
const STATE = join(HERE, "state.json");
const EXECUTE = process.argv.includes("--execute");

const RPC = process.env.BOND_KEEPER_RPC || "https://arb1.arbitrum.io/rpc";
const PARAMS_V2 =
  "tuple(address token,address project,uint128 capacity,uint128 poolSide,uint128 walletCap,uint256 startPrice,uint256 floorPrice,uint16 decayBpsPerDay,uint16 bumpBps,uint16 lpBps,uint16 earnBps,uint32 release,uint32 duration,uint32 lockDuration,uint64 earnTerm,uint24 poolFee,int24 tickSpacing,uint16 maxDiscountBps,uint16 maxPerHourBps)";
const PARAMS_V3 = PARAMS_V2.replace("uint16 maxPerHourBps)", "uint16 maxPerHourBps,address hooks)");
// v2 = the SDM pilot (Dec 19); v3 = buyer refunds, never above market, Launch-hook pools (Dec 20)
const FACTORIES = [
  { address: "0x27b55bf37A428cc44e31Ff9D14D86dED015C1c09", tuple: PARAMS_V2, v3: false },
  { address: process.env.BOND_FACTORY_V3 || "0xcB8FB9B550B5D68f3273A0B854Dc5D9A01564331", tuple: PARAMS_V3, v3: true },
];
const ZERO = "0x0000000000000000000000000000000000000000";
const POOL_MANAGER = "0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32";
const USDC = "0xaf88d065e77c8cC2239327C5EDb3A432268e5831";
// The tokens come from the factory: every open bond's token is priced, every ended bond is closed and its liquidity
// step run, with nothing to configure per bond.
const bondAbi = (tuple) => [
  `function params() view returns (${tuple})`,
  "function isOpen() view returns (bool)",
  "function closed() view returns (bool)",
  "function poolShareDone() view returns (bool)",
  "function lpQuote() view returns (uint256)",
  "function endTime() view returns (uint64)",
  "function sold() view returns (uint128)",
  "function close()",
  "function lockLiquidity(uint160 minSqrtPriceX96, uint160 maxSqrtPriceX96, uint256 minTokenUsed, uint256 minQuoteUsed, uint256 deadline) returns (uint256, address)",
  "function closedAt() view returns (uint64)",
  "function refundPoolShare()",
];
const LP_GRACE_S = 30 * 86_400;
const ERC20_ABI = ["function symbol() view returns (string)", "function decimals() view returns (uint8)"];
const LOCK_WINDOW_BPS = 50n; // the liquidity step runs only within ±0.5% of the pool price the keeper just read

const SAMPLE_KEEP_S = 45 * 60;
const MEDIAN_WINDOW_S = 20 * 60;
const FAST_WINDOW_S = 5 * 60; // the fast median follows a rally within minutes
const POST_EVERY_S = 10 * 60;
const MIN_SAMPLES = 3; // ≥ 3 samples (~10+ minutes of history) before the first post
const MAX_DROP_BPS = 1000n; // a post never sits more than 10% under the last one (drags take many posts)
const Q96 = 1n << 96n;

const FACTORY_ABI = [
  "function openBond(address) view returns (address)",
  "function refPrice(address) view returns (uint192 price, uint64 updatedAt, uint192 hCur, uint64 bucket, uint192 hPrev)",
  "function postPrice(address token, uint256 price)",
  "function hasRole(bytes32,address) view returns (bool)",
  "function KEEPER_ROLE() view returns (bytes32)",
  "function bondsLength() view returns (uint256)",
  "function allBonds(uint256) view returns (address)",
];
const PM_ABI = ["function extsload(bytes32) view returns (bytes32)"];

const log = (msg, extra = {}) => console.log(JSON.stringify({ t: new Date().toISOString(), msg, ...extra }));

function loadState() {
  if (!existsSync(STATE)) return {};
  try {
    return JSON.parse(readFileSync(STATE, "utf8"));
  } catch {
    return {};
  }
}

function saveState(s) {
  const tmp = `${STATE}.tmp`;
  writeFileSync(tmp, JSON.stringify(s, null, 1));
  renameSync(tmp, STATE);
}

// Same as v4-core StateLibrary.getSlot0: pools mapping at slot 6, slot0 is the first word of Pool.State.
async function sqrtPrice(pm, t) {
  const [c0, c1] = t.token.toLowerCase() < USDC.toLowerCase() ? [t.token, USDC] : [USDC, t.token];
  const coder = AbiCoder.defaultAbiCoder();
  const poolId = keccak256(coder.encode(["address", "address", "uint24", "int24", "address"], [c0, c1, t.fee, t.spacing, t.hooks]));
  const slot = keccak256(coder.encode(["bytes32", "uint256"], [poolId, 6n]));
  const word = BigInt(await pm.extsload(slot));
  return word & ((1n << 160n) - 1n);
}

// The bond's units: USDC raw per ONE WHOLE token × 1e18 (ProjectBond._spotFromSqrt).
function spotFromSqrt(sq, t) {
  const scale = 10n ** BigInt(t.decimals) * 10n ** 18n;
  if (t.token.toLowerCase() < USDC.toLowerCase()) return (((sq * sq) / Q96) * scale) / Q96;
  return (((Q96 * Q96) / sq) * scale) / sq;
}

const median = (xs) => {
  const s = [...xs].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
  const m = Math.floor(s.length / 2);
  return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2n;
};

function upgradeState(s) {
  // the first keeper kept { factory, [token]: { samples, lastPost } } for the v2 factory only
  if (s.samples && s.posts) return s;
  const out = { samples: {}, posts: {} };
  for (const [k, v] of Object.entries(s)) {
    if (!v?.samples) continue;
    out.samples[`${k.toLowerCase()}:20000:400:${ZERO}`] = v.samples;
    if (s.factory) out.posts[`${s.factory.toLowerCase()}:${k.toLowerCase()}`] = v.lastPost ?? 0;
  }
  return out;
}

async function main() {
  const provider = new JsonRpcProvider(RPC, 42161, { staticNetwork: true });
  const pm = new Contract(POOL_MANAGER, PM_ABI, provider);
  const now = Math.floor(Date.now() / 1000);
  const state = upgradeState(loadState());
  for (const f of FACTORIES) {
    try {
      await runFactory(f, provider, pm, state, now);
    } catch (e) {
      log("factory run failed", { factory: f.address, error: String(e?.shortMessage || e?.message || e) });
    }
  }
  saveState(state);
}

async function runFactory(f, provider, pm, state, now) {
  const FACTORY_ADDR = f.address;
  const BOND_ABI = bondAbi(f.tuple);
  const factoryRead = new Contract(FACTORY_ADDR, FACTORY_ABI, provider);

  let signer = null;
  if (EXECUTE) {
    if (!process.env.PRIVATE_KEY) throw new Error("--execute needs PRIVATE_KEY (the Doggy keeper key) in the env file");
    signer = new Wallet(process.env.PRIVATE_KEY, provider);
    const role = await factoryRead.KEEPER_ROLE();
    if (!(await factoryRead.hasRole(role, signer.address))) {
      log("keeper key has no KEEPER_ROLE on the factory yet; sampling only", { factory: FACTORY_ADDR, keeper: signer.address });
      signer = null;
    }
  }

  // every bond the factory opened, and what each one needs
  const n = Number(await factoryRead.bondsLength());
  const bondAddrs = await Promise.all(Array.from({ length: n }, (_, i) => factoryRead.allBonds(i)));
  const bonds = await Promise.all(
    bondAddrs.map(async (a) => {
      const b = new Contract(a, BOND_ABI, provider);
      const [p, isOpen, closed, poolShareDone, lpQuote, endTime, sold] = await Promise.all([b.params(), b.isOpen(), b.closed(), b.poolShareDone(), b.lpQuote(), b.endTime(), b.sold()]);
      return { address: a, p, isOpen, closed, poolShareDone, lpQuote, endTime: Number(endTime), sold, ended: now >= Number(endTime) || sold === p.capacity };
    }),
  );
  const tokens = new Map();
  for (const bd of bonds) {
    if (!bd.isOpen) continue;
    const key = bd.p.token.toLowerCase();
    if (tokens.has(key)) continue;
    const erc = new Contract(bd.p.token, ERC20_ABI, provider);
    const [symbol, decimals] = await Promise.all([erc.symbol().catch(() => "?"), erc.decimals().then(Number)]);
    tokens.set(key, { symbol, token: bd.p.token, decimals, fee: Number(bd.p.poolFee), spacing: Number(bd.p.tickSpacing), hooks: f.v3 ? bd.p.hooks : ZERO });
  }

  // 1. close bonds that ended or sold out (anyone may; the keeper pays the gas)
  for (const bd of bonds) {
    if (bd.closed || !bd.ended) continue;
    if (!signer) {
      log(EXECUTE ? "would close, but the keeper can't send" : "dry run: would close", { bond: bd.address });
      continue;
    }
    try {
      const tx = await new Contract(bd.address, BOND_ABI, signer).close();
      const rc = await tx.wait();
      bd.closed = true;
      log("closed", { bond: bd.address, tx: tx.hash, status: rc?.status });
    } catch (e) {
      log("close failed", { bond: bd.address, error: String(e?.shortMessage || e?.message || e) });
    }
  }

  // 2. the liquidity step for closed bonds, inside a tight window around the pool price read right now
  for (const bd of bonds) {
    if (!bd.closed || bd.poolShareDone || bd.lpQuote === 0n) continue;
    const t = { token: bd.p.token, fee: Number(bd.p.poolFee), spacing: Number(bd.p.tickSpacing), hooks: f.v3 ? bd.p.hooks : ZERO };
    const sq = await sqrtPrice(pm, t);
    if (sq === 0n || !signer) {
      log(signer ? "pool has no price; can't lock" : "dry run: would lock liquidity", { bond: bd.address });
      continue;
    }
    const lo = (sq * (10_000n - LOCK_WINDOW_BPS)) / 10_000n;
    const hi = (sq * (10_000n + LOCK_WINDOW_BPS)) / 10_000n;
    try {
      const tx = await new Contract(bd.address, BOND_ABI, signer).lockLiquidity(lo, hi, 0n, (bd.lpQuote * 99n) / 100n, BigInt(now + 300));
      const rc = await tx.wait();
      log("liquidity locked", { bond: bd.address, tx: tx.hash, status: rc?.status });
    } catch (e) {
      // e.g. KeeperOutOfRange: the pool moved more than 5% from what buyers paid; the project's Safe can run it
      log("lock refused", { bond: bd.address, error: String(e?.shortMessage || e?.message || e) });
    }
  }

  // 2b. v3: 30 days after a close whose liquidity step never ran, the pool share becomes buyer refunds
  if (f.v3) {
    for (const bd of bonds) {
      if (!bd.closed || bd.poolShareDone) continue;
      const b = new Contract(bd.address, BOND_ABI, provider);
      const closedAt = Number(await b.closedAt());
      if (closedAt === 0 || now < closedAt + LP_GRACE_S) continue;
      if (!signer) {
        log("dry run: would turn the pool share into buyer refunds", { bond: bd.address });
        continue;
      }
      try {
        const tx = await new Contract(bd.address, BOND_ABI, signer).refundPoolShare();
        const rc = await tx.wait();
        log("pool share refunded to buyers", { bond: bd.address, tx: tx.hash, status: rc?.status });
      } catch (e) {
        log("refund failed", { bond: bd.address, error: String(e?.shortMessage || e?.message || e) });
      }
    }
  }

  // 3. price every open bond's token
  for (const t of tokens.values()) {
    const poolKey = `${t.token.toLowerCase()}:${t.fee}:${t.spacing}:${t.hooks.toLowerCase()}`;
    const postKey = `${FACTORY_ADDR.toLowerCase()}:${t.token.toLowerCase()}`;
    const st = { samples: state.samples[poolKey] ?? [], lastPost: state.posts[postKey] ?? 0 };
    const sq = await sqrtPrice(pm, t);
    if (sq === 0n) {
      log("pool has no price", { token: t.symbol });
      continue;
    }
    const spot = spotFromSqrt(sq, t);
    st.samples.push([now, spot.toString()]);
    st.samples = st.samples.filter(([at]) => now - at <= SAMPLE_KEEP_S);
    state.samples[poolKey] = st.samples;

    const recent = st.samples.filter(([at]) => now - at <= MEDIAN_WINDOW_S).map(([, p]) => BigInt(p));
    const fast = st.samples.filter(([at]) => now - at <= FAST_WINDOW_S).map(([, p]) => BigInt(p));
    const slowMed = recent.length ? median(recent) : 0n;
    const fastMed = fast.length ? median(fast) : 0n;
    const med = fastMed > slowMed ? fastMed : slowMed;
    const bond = await factoryRead.openBond(t.token);
    const [onchain, at] = await factoryRead.refPrice(t.token);
    const recentPost = onchain > 0n && now - Number(at) <= 2 * 3600;
    const floor = recentPost ? (onchain * (10_000n - MAX_DROP_BPS)) / 10_000n : 0n;
    const post = med > floor ? med : floor;
    const due = now - Math.max(st.lastPost, Number(at)) >= POST_EVERY_S;
    const info = { factory: FACTORY_ADDR, token: t.symbol, spot: spot.toString(), median: med.toString(), post: post.toString(), samples: recent.length, bond, onchain: onchain.toString(), postedAt: Number(at) };

    if (bond === ZERO) {
      log("sampled; no open bond, nothing to post", info);
      continue;
    }
    if (recent.length < MIN_SAMPLES) {
      log("sampled; not enough history to post yet", info);
      continue;
    }
    if (!due) {
      log("sampled; posted recently", info);
      continue;
    }
    if (!signer) {
      log(EXECUTE ? "would post, but the keeper can't send" : "dry run: would post the median", info);
      continue;
    }
    const tx = await new Contract(FACTORY_ADDR, FACTORY_ABI, signer).postPrice(t.token, post);
    const rc = await tx.wait();
    state.posts[postKey] = now;
    log("posted", { ...info, tx: tx.hash, status: rc?.status });
  }
}

main().catch((e) => {
  log("error", { error: String(e?.shortMessage || e?.message || e) });
  process.exit(1);
});
