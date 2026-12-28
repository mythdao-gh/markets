// Markets dApp — credits-first, address-first, trustless (plan §5).
// Verification model: an event is trusted iff (a) it was emitted by the configured
// factory's EventCreated log (explore mode) or (b) its beacon-proxy implementation
// resolves through the configured beacon to the version-pinned trusted
// implementation (address mode). Inputs are on-chain only; no backend.
import { BrowserProvider, Contract, Interface, formatUnits, getAddress, parseUnits } from "ethers";
import { isPrivacySupported, runCoinsPrivately, shieldErc20 } from "@mythdao/contract-api/private-coin";
import { bootstrapRailgunSession, type RailgunHost } from "@mythdao/contract-api/host-railgun";
import { renderAdmin, type GovernanceEntry } from "./admin";
import { renderFutarchy } from "./futarchy";
import { readGovernedProxy } from "./governed";

interface Config {
  chainId?: number;
  factory: string;
  /** G-6: one MultiBeacon serving the whole markets set. */
  beacon?: string;
  eventId?: string;
  outcomeId?: string;
  /** legacy single-beacon fields (pre-G-6 configs) */
  eventBeacon?: string;
  outcomeBeacon?: string;
  trustedEventImpl: string;
  trustedOutcomeImpl: string;
  governance?: GovernanceEntry[];
  underlying: string;
  resolver: string;
  credits: string;
  stakeToken?: string;
  feeTokenAddress?: string | null;
  rpcUrl?: string;
  futarchy?: string[];
}


const EVENT_IFACE = new Interface([
  "function state() view returns (uint8 status, uint8 winner, uint256 resolutionBlock)",
  "function outcomeCount() view returns (uint8)",
  "function outcomeToken(uint8) view returns (address)",
  "function metadataURI() view returns (string)",
  "function deposit(uint8 outcome, uint256 amount)",
  "function redeem(uint8 outcome)",
]);
const TOKEN_IFACE = new Interface([
  "function balanceOf(address) view returns (uint256)",
  "function realOf(address) view returns (uint256)",
  "function fakeOf(address) view returns (uint256)",
]);
const CREDITS_IFACE = new Interface([
  "function creditsOf(address) view returns (uint256)",
  "function claimWelcome()",
  "function convertToFake(address event_, uint8 outcome, uint256 amount)",
  "function convertToCredits(address event_, uint8 outcome, uint256 amount)",
]);
const UNDERLYING_IFACE = new Interface([
  "function approve(address spender, uint256 amount) returns (bool)",
  "function decimals() view returns (uint8)",
]);
const FUTARCHY_IFACE = new Interface(["function decide() returns (bool)", "function execute()"]);
const FACTORY_IFACE = new Interface(["event EventCreated(address indexed event_, address indexed underlying, uint8 outcomes, uint256 resolutionBlock, string metadataURI)"]);

declare global {
  interface Window {
    ethereum?: { request: (a: { method: string; params?: unknown[] }) => Promise<unknown> };
  }
}

const app = document.getElementById("app")!;
let cfg: Config;
let provider: BrowserProvider;
let account: string | null = null;
let mode: "credits" | "real" | "private" = "credits"; // credits-first default

function el(html: string) {
  app.innerHTML = html;
}

async function init() {
  cfg = await (await fetch("/config.json")).json();
  render();
}

function render() {
  el(`
    <div class="card row">
      <button id="connect">${account ? account.slice(0, 10) + "…" : "connect wallet"}</button>
      <label>mode: <select id="mode">
        <option value="credits" ${mode === "credits" ? "selected" : ""}>credits</option>
        <option value="real" ${mode === "real" ? "selected" : ""}>real</option>
        <option value="private" ${mode === "private" ? "selected" : ""} ${isPrivacySupported(cfg.chainId) ? "" : "disabled"}>private (RAILGUN)</option>
      </label></label>
      ${account ? `<span id="balances" class="muted"></span>` : ""}
    </div>
    <div class="card">
      <h3>Open an event by address</h3>
      <div class="row"><input id="addr" placeholder="0x… event address"/><button id="open">verify & open</button></div>
      <div id="openStatus" class="muted"></div>
    </div>
    <div class="card">
      <h3>Explore events (on-chain logs)</h3>
      <button id="explore">scan factory logs</button>
      <div id="events"></div>
    </div>
    <div id="detail"></div>
    <div id="futarchy"></div>
    <div id="admin"></div>
  `);
  void renderFutarchy(
    document.getElementById("futarchy")!,
    cfg,
    account,
    account ? provider : null,
    futarchyAct,
  );
  void renderAdmin(document.getElementById("admin")!, cfg, account, account ? provider : null);
  document.getElementById("connect")!.onclick = connect;
  document.getElementById("mode")!.onchange = (e) => {
    mode = (e.target as HTMLSelectElement).value as typeof mode;
    render();
  };
  document.getElementById("open")!.onclick = openByAddress;
  document.getElementById("explore")!.onclick = explore;
  if (account) refreshBalances();
}

async function connect() {
  if (!window.ethereum) {
    alert("no EIP-1193 wallet");
    return;
  }
  provider = new BrowserProvider(window.ethereum);
  const accounts = (await window.ethereum.request({ method: "eth_requestAccounts" })) as string[];
  account = getAddress(accounts[0]);
  render();
}

async function refreshBalances() {
  if (!account) return;
  const credits = new Contract(cfg.credits, CREDITS_IFACE, provider);
  const c = (await credits.creditsOf(account)) as bigint;
  document.getElementById("balances")!.innerHTML = `credits: <span class="credits">${c.toString()}</span>`;
}

/// Trustless verification (address mode, G-9): the address must be a governed
/// proxy whose (beacon, id) is the configured Event id and whose beacon-resolved
/// implementation is the version-pinned trusted Event impl.
///
/// The read is the shared function-first path (`beacon()`/`id()`, slot fallback,
/// then `beacon.implementation(id)`) — the same helper a listener or a proof
/// verifier uses, so the dApp and the off-chain readers agree on what an event
/// "is".
async function verifyEvent(addr: string): Promise<string | null> {
  const code = await provider.getCode(addr);
  if (code === "0x") return "no contract at that address";
  const gov = await readGovernedProxy(provider as never, addr);
  if (!gov.isProxy || !gov.beacon) return "not a governed proxy";
  if (cfg.beacon) {
    if (gov.beacon.toLowerCase() !== cfg.beacon.toLowerCase()) return "not a proxy of the trusted beacon";
    if (cfg.eventId && gov.id && gov.id.toLowerCase() !== cfg.eventId.toLowerCase()) {
      return "wrong governance id (not an Event)";
    }
  } else if (cfg.eventBeacon) {
    if (gov.beacon.toLowerCase() !== cfg.eventBeacon.toLowerCase()) return "not a proxy of the trusted event beacon";
  }
  if (!gov.implementation || gov.implementation.toLowerCase() !== cfg.trustedEventImpl.toLowerCase()) {
    return "untrusted implementation (wrong version)";
  }
  return null;
}

async function openByAddress() {
  const status = document.getElementById("openStatus")!;
  if (!account) return (status.textContent = "connect first");
  let addr: string;
  try {
    addr = getAddress((document.getElementById("addr") as HTMLInputElement).value.trim());
  } catch {
    return (status.textContent = "invalid address");
  }
  status.textContent = "verifying on-chain…";
  const err = await verifyEvent(addr);
  if (err) return (status.innerHTML = `<span class="err">✗ ${err}</span>`);
  status.innerHTML = `<span class="ok">✓ verified event</span>`;
  await showEvent(addr);
}

/// Explore mode: factory logs straight from the RPC (no indexer, no backend).
async function explore() {
  if (!account) await connect();
  const div = document.getElementById("events")!;
  div.textContent = "scanning…";
  const factory = new Contract(cfg.factory, FACTORY_IFACE, provider);
  const logs = await factory.queryFilter("EventCreated", 0, "latest");
  if (logs.length === 0) return (div.textContent = "no events yet");
  div.innerHTML = logs
    .map((l) => {
      const e = (l as unknown as { args: { event_: string; resolutionBlock: bigint; metadataURI: string } }).args;
      return `<div class="row"><code>${e.event_}</code> <span class="muted">${e.metadataURI} · resolves at block ${e.resolutionBlock}</span>
        <button data-addr="${e.event_}" class="openEvt">open</button></div>`;
    })
    .join("");
  for (const b of document.querySelectorAll<HTMLButtonElement>(".openEvt")) {
    b.onclick = () => showEvent(b.dataset.addr!);
  }
}

function railgunHost(): RailgunHost {
  if (!window.ethereum || !account) throw new Error("connect first");
  return {
    chainId: cfg.chainId ?? 31337,
    rpcUrl: cfg.rpcUrl ?? "http://127.0.0.1:8545",
    provider: window.ethereum as never,
    account: account as `0x${string}`,
    feeTokenAddress: (cfg.feeTokenAddress ?? undefined) as `0x${string}` | undefined,
    onStatus: (m) => status(`privacy: ${m}`),
  };
}

function status(msg: string) {
  const d = document.getElementById("openStatus");
  if (d) d.textContent = msg;
}

/** Shield underlying into the user's RAILGUN balance (public on-ramp tx). */
async function shieldUnderlying(amount: bigint) {
  const host = railgunHost();
  const session = await bootstrapRailgunSession(host);
  const sh = await shieldErc20(
    { ...host, railgunAddress: session.railgunAddress, shieldPrivateKey: session.shieldPrivateKey },
    cfg.underlying as `0x${string}`,
    amount,
  );
  const s = await provider.getSigner();
  const u = new Contract(cfg.underlying, UNDERLYING_IFACE, s);
  await (await u.approve(sh.to, amount)).wait();
  await (await s.sendTransaction({ to: sh.to, data: sh.data })).wait();
}

/// Decide or execute a futarchy decision (both are permissionless once the
/// decision's resolution block has passed).
async function futarchyAct(addr: string, act: "decide" | "execute") {
  if (!account) await connect();
  const s = await provider.getSigner();
  const c = new Contract(addr, FUTARCHY_IFACE, s);
  try {
    const tx = act === "decide" ? await c.decide() : await c.execute();
    await tx.wait();
  } catch (e) {
    status(act + " failed: " + (e instanceof Error ? e.message.slice(0, 120) : String(e)));
    return;
  }
  render();
}

async function showEvent(addr: string) {
  if (!account) await connect();
  const evt = new Contract(addr, EVENT_IFACE, provider);
  const [status, winner, rb] = (await evt.state()) as [bigint, bigint, bigint];
  const n = Number(await evt.outcomeCount());
  const meta = (await evt.metadataURI()) as string;
  const statusName = ["Open", "Resolved", "Unwound"][Number(status)];
  const rows: string[] = [];
  const credits = new Contract(cfg.credits, CREDITS_IFACE, provider);
  const myCredits = (await credits.creditsOf(account!)) as bigint;

  for (let k = 0; k < n; k++) {
    const tokenAddr = (await evt.outcomeToken(k)) as string;
    const t = new Contract(tokenAddr, TOKEN_IFACE, provider);
    const [real, fake] = (await Promise.all([t.realOf(account!), t.fakeOf(account!)])) as [bigint, bigint];
    rows.push(`
      <div class="card">
        <b>outcome #${k}</b>
        <span class="muted"> · you: <span class="real">${real}</span> real + <span class="credits">${fake}</span> fake</span>
        <div class="row">
          <input id="amt${k}" placeholder="amount" type="number" min="0"/>
          <button id="go${k}">${mode === "credits" ? "convert credits → fake" : mode === "private" ? "deposit privately" : "deposit real"}</button>
          ${Number(status) !== 0 ? `<button id="red${k}">redeem${mode === "private" ? " privately" : ""}</button>` : ""}
        </div>
      </div>`);
  }

  document.getElementById("detail")!.innerHTML = `
    <div class="card">
      <h3>${meta}</h3>
      <div class="muted"><code>${addr}</code></div>
      <div>status: <b>${statusName}</b>${Number(status) === 1 ? ` — winner: outcome #${winner}` : ""}
        · resolution block ${rb}</div>
      <div class="row">credits: <span class="credits">${myCredits}</span>
        <button id="welcome">claim welcome credits</button>
        ${mode === "private" ? `<input id="shieldAmt" placeholder="amount" type="number" min="0"/><button id="shield">shield underlying</button>` : ""}</div>
      ${mode === "private" ? `<div class="muted">private mode: deposits/redeems run over RAILGUN (positions live in your shielded balance). Credits stay public.</div>` : ""}
      ${rows.join("")}
    </div>`;

  document.getElementById("welcome")!.onclick = async () => {
    const s = await provider.getSigner();
    await (await new Contract(cfg.credits, CREDITS_IFACE, s).claimWelcome()).wait();
    showEvent(addr);
  };
  const shieldBtn = document.getElementById("shield");
  if (shieldBtn) {
    shieldBtn.onclick = async () => {
      const amt = BigInt((document.getElementById("shieldAmt") as HTMLInputElement).value || "0");
      if (amt <= 0n) return;
      await shieldUnderlying(amt);
      showEvent(addr);
    };
  }
  for (let k = 0; k < n; k++) {
    document.getElementById(`go${k}`)!.onclick = async () => {
      const amt = BigInt((document.getElementById(`amt${k}`) as HTMLInputElement).value || "0");
      if (amt <= 0n) return;
      const s = await provider.getSigner();
      if (mode === "credits") {
        await (await new Contract(cfg.credits, CREDITS_IFACE, s).convertToFake(addr, k, amt)).wait();
      } else if (mode === "private") {
        // approve + deposit over RAILGUN; the minted outcome tokens re-shield to
        // the user's 0zk balance (Relay Adapt receives them).
        const tokenAddr = (await evt.outcomeToken(k)) as string;
        await runCoinsPrivately(railgunHost(), [
          {
            to: cfg.underlying as `0x${string}`,
            data: UNDERLYING_IFACE.encodeFunctionData("approve", [addr, amt]) as `0x${string}`,
            spends: [],
            receives: [],
          },
          {
            to: addr as `0x${string}`,
            data: EVENT_IFACE.encodeFunctionData("deposit", [k, amt]) as `0x${string}`,
            spends: [{ token: cfg.underlying as `0x${string}`, amount: amt }],
            receives: [tokenAddr as `0x${string}`],
          },
        ]);
      } else {
        const u = new Contract(cfg.underlying, UNDERLYING_IFACE, s);
        await (await u.approve(addr, amt)).wait();
        await (await new Contract(addr, EVENT_IFACE, s).deposit(k, amt)).wait();
      }
      showEvent(addr);
    };
    const red = document.getElementById(`red${k}`);
    if (red) {
      red.onclick = async () => {
        if (mode === "private") {
          // unshield the entered amount of the outcome token, redeem (burns the
          // whole Relay Adapt balance), re-shield the underlying payout.
          const amt = BigInt((document.getElementById(`amt${k}`) as HTMLInputElement).value || "0");
          if (amt <= 0n) return;
          const tokenAddr = (await evt.outcomeToken(k)) as string;
          await runCoinsPrivately(railgunHost(), [
            {
              to: addr as `0x${string}`,
              data: EVENT_IFACE.encodeFunctionData("redeem", [k]) as `0x${string}`,
              spends: [{ token: tokenAddr as `0x${string}`, amount: amt }],
              receives: [cfg.underlying as `0x${string}`],
            },
          ]);
        } else {
          const s = await provider.getSigner();
          await (await new Contract(addr, EVENT_IFACE, s).redeem(k)).wait();
        }
        showEvent(addr);
      };
    }
  }
}

init();
