// Doggy Diamondz Bonds — price keeper. Runs every 5 minutes (Temporal job `bond-price-keeper`).
//
// Each run samples each bond token's Uniswap v4 pool price and keeps the last 45 minutes of samples in state.json.
// While the token has an open bond, every 10 minutes it posts the higher of the 20-minute and 5-minute MEDIANS to
// ProjectBondFactory.postPrice (KEEPER_ROLE), never more than 10% under its last post. The factory keeps the 2-hour
// high of the posts; a bond never sells more than its maxDiscountBps under it, pauses buys when the pool sits that far
// under it, and pauses buys if the keeper goes 45 minutes without a post.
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
const FACTORY = "0x27b55bf37A428cc44e31Ff9D14D86dED015C1c09"; // ProjectBondFactory v2 (keeper reference price), Dec 19
const FACTORY_ADDR = process.env.BOND_FACTORY || FACTORY;
const POOL_MANAGER = "0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32";
const USDC = "0xaf88d065e77c8cC2239327C5EDb3A432268e5831";
const TOKENS = [
  // SDM/USDC v4 pool: fee 2%, tick spacing 400, no hooks
  { symbol: "SDM", token: "0x602b869eEf1C9F0487F31776bad8Af3C4A173394", decimals: 18, fee: 20000, spacing: 400 },
];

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
  const poolId = keccak256(coder.encode(["address", "address", "uint24", "int24", "address"], [c0, c1, t.fee, t.spacing, "0x0000000000000000000000000000000000000000"]));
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

async function main() {
  const provider = new JsonRpcProvider(RPC, 42161, { staticNetwork: true });
  const pm = new Contract(POOL_MANAGER, PM_ABI, provider);
  const factoryRead = new Contract(FACTORY_ADDR, FACTORY_ABI, provider);
  const now = Math.floor(Date.now() / 1000);
  const state = loadState();
  state.factory ??= FACTORY_ADDR;
  if (state.factory.toLowerCase() !== FACTORY_ADDR.toLowerCase()) {
    // a new factory: old post times don't apply to it, samples (pool prices) still do
    state.factory = FACTORY_ADDR;
    for (const k of Object.keys(state)) if (state[k]?.lastPost) state[k].lastPost = 0;
  }

  let signer = null;
  if (EXECUTE) {
    if (!process.env.PRIVATE_KEY) throw new Error("--execute needs PRIVATE_KEY (the Doggy keeper key) in the env file");
    signer = new Wallet(process.env.PRIVATE_KEY, provider);
    const role = await factoryRead.KEEPER_ROLE();
    if (!(await factoryRead.hasRole(role, signer.address))) {
      log("keeper key has no KEEPER_ROLE on the factory yet; sampling only", { keeper: signer.address });
      signer = null;
    }
  }

  for (const t of TOKENS) {
    const st = (state[t.token] ??= { samples: [], lastPost: 0 });
    const sq = await sqrtPrice(pm, t);
    if (sq === 0n) {
      log("pool has no price", { token: t.symbol });
      continue;
    }
    const spot = spotFromSqrt(sq, t);
    st.samples.push([now, spot.toString()]);
    st.samples = st.samples.filter(([at]) => now - at <= SAMPLE_KEEP_S);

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
    const info = { token: t.symbol, spot: spot.toString(), median: med.toString(), post: post.toString(), samples: recent.length, bond, onchain: onchain.toString(), postedAt: Number(at) };

    if (bond === "0x0000000000000000000000000000000000000000") {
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
    st.lastPost = now;
    log("posted", { ...info, tx: tx.hash, status: rc?.status });
  }
  saveState(state);
}

main().catch((e) => {
  log("error", { error: String(e?.shortMessage || e?.message || e) });
  process.exit(1);
});
