// Futarchy readout: a decision is two conditional markets; its verdict is the
// comparison of their frozen real-supply odds. Trustless: everything is read
// from the contracts (and, for address mode, verified by the same beacon +
// implementation check the event panel uses).
//
// DOM is built with createElement/textContent: decision addresses can be pasted
// by the user, so nothing from chain input goes through innerHTML.
import {
  Contract,
  JsonRpcProvider,
  getAddress,
  type BrowserProvider,
} from "ethers";

const DECISION_IFACE = [
  "function config() view returns (address passEvent, address failEvent, uint64 resolutionBlock, uint256 minPool, address target, uint256 value, bytes data)",
  "function status() view returns (uint8)",
  "function passed() view returns (bool)",
  "function executed() view returns (bool)",
  "function passGood() view returns (uint256)",
  "function passTotal() view returns (uint256)",
  "function failGood() view returns (uint256)",
  "function failTotal() view returns (uint256)",
  "function decide() returns (bool)",
  "function execute()",
];

const EVENT_IFACE = [
  "function state() view returns (uint8 status, uint8 winner, uint256 resolutionBlock)",
  "function metadataURI() view returns (string)",
];

export interface FutarchyDecisionView {
  address: string;
  passEvent: string;
  failEvent: string;
  passMeta: string;
  failMeta: string;
  resolutionBlock: bigint;
  minPool: bigint;
  target: string;
  value: bigint;
  status: number; // 0 Open, 1 Undecided, 2 Decided
  passed: boolean;
  executed: boolean;
  passGood: bigint;
  passTotal: bigint;
  failGood: bigint;
  failTotal: bigint;
}

export const STATUS_NAMES = ["Open", "Undecided", "Decided"] as const;

async function metaOf(provider: BrowserProvider | JsonRpcProvider, event: string): Promise<string> {
  try {
    return String(await new Contract(event, EVENT_IFACE, provider).metadataURI());
  } catch {
    return "";
  }
}

/// Read a decision's pinned config + verdict. Odds are the frozen real-supply
/// ratio of each 2-outcome market (deposits close at its resolution block).
export async function readDecision(
  provider: BrowserProvider | JsonRpcProvider,
  address: string,
): Promise<FutarchyDecisionView> {
  const c = new Contract(address, DECISION_IFACE, provider);
  const [cfg, status, passed, executed, pg, pt, fg, ft] = await Promise.all([
    c.config(),
    c.status(),
    c.passed(),
    c.executed(),
    c.passGood(),
    c.passTotal(),
    c.failGood(),
    c.failTotal(),
  ]);
  const passEvent = getAddress(cfg[0] as string);
  const failEvent = getAddress(cfg[1] as string);
  const [passMeta, failMeta] = await Promise.all([
    metaOf(provider, passEvent),
    metaOf(provider, failEvent),
  ]);
  return {
    address: getAddress(address),
    passEvent,
    failEvent,
    passMeta,
    failMeta,
    resolutionBlock: cfg[2] as bigint,
    minPool: cfg[3] as bigint,
    target: getAddress(cfg[4] as string),
    value: cfg[5] as bigint,
    status: Number(status),
    passed: Boolean(passed),
    executed: Boolean(executed),
    passGood: pg as bigint,
    passTotal: pt as bigint,
    failGood: fg as bigint,
    failTotal: ft as bigint,
  };
}

/// `p_good` for a market as a percentage with two decimals (integer-only).
export function pct(good: bigint, total: bigint): string {
  if (total === 0n) return "—";
  const bps = (good * 10000n) / total;
  const whole = bps / 100n;
  const frac = (bps % 100n).toString().padStart(2, "0");
  return `${whole}.${frac}%`;
}

/// The verdict line for a decision, as plain text (used by DOM + tests).
export function verdictText(d: FutarchyDecisionView): string {
  if (d.status === 2) {
    const base = d.passed ? "PASSED" : "REJECTED";
    return d.passed && d.executed ? `${base} (executed)` : base;
  }
  if (d.status === 1) return "UNDECIDED — a market was below minPool at T";
  return `open until block ${d.resolutionBlock}`;
}

function el<K extends keyof HTMLElementTagNameMap>(
  tag: K,
  opts: { class?: string; text?: string; data?: Record<string, string> } = {},
): HTMLElementTagNameMap[K] {
  const node = document.createElement(tag);
  if (opts.class) node.className = opts.class;
  if (opts.text !== undefined) node.textContent = opts.text;
  if (opts.data) for (const [k, v] of Object.entries(opts.data)) node.dataset[k] = v;
  return node;
}

/// Render the futarchy panel. Decisions come from `cfg.futarchy` (an array of
/// FutarchyDecision addresses); the input adds one by pasting its address.
export async function renderFutarchy(
  container: HTMLElement,
  cfg: { futarchy?: string[]; rpcUrl?: string },
  account: string | null,
  browserProvider: BrowserProvider | null,
  onAct: (address: string, act: "decide" | "execute") => Promise<void>,
): Promise<void> {
  const reader: BrowserProvider | JsonRpcProvider =
    browserProvider ?? new JsonRpcProvider(cfg.rpcUrl);
  container.replaceChildren();
  container.append(el("h3", { text: "Futarchy decisions" }));

  const addCard = el("div", { class: "card" });
  const row = el("div", { class: "row" });
  const input = el("input");
  input.placeholder = "0x… FutarchyDecision address";
  const addBtn = el("button", { text: "show" });
  row.append(input, addBtn);
  addCard.append(
    row,
    el("div", {
      class: "muted small",
      text: "A decision is two conditional markets; pass iff p(good|pass) > p(good|fail) at the resolution block. Odds come from the outcome tokens' frozen real supplies.",
    }),
  );
  container.append(addCard);

  for (const addr of cfg.futarchy ?? []) {
    const card = el("div", { class: "card", data: { futarchy: addr } });
    let d: FutarchyDecisionView;
    try {
      d = await readDecision(reader, addr);
    } catch {
      card.append(el("div", { class: "mono small", text: addr }), el("span", { class: "err", text: "read failed" }));
      container.append(card);
      continue;
    }
    const statusName = STATUS_NAMES[d.status] ?? `#${d.status}`;
    const head = el("h4", { text: "decision " });
    head.append(el("span", { class: "muted", text: statusName }));

    const verdict = el("div");
    const vClass = d.status === 2 ? (d.passed ? "ok" : "err") : d.status === 1 ? "err" : "muted";
    verdict.append(el("span", { class: vClass, text: verdictText(d) }));

    const oddsLine = el("div", {
      class: "muted small",
      text:
        `pass market${d.passMeta ? ` (${d.passMeta})` : ""}: p(good) = ${pct(d.passGood, d.passTotal)} (${d.passGood}/${d.passTotal})` +
        ` · fail market${d.failMeta ? ` (${d.failMeta})` : ""}: p(good) = ${pct(d.failGood, d.failTotal)} (${d.failGood}/${d.failTotal})`,
    });
    const meta = el("div", {
      class: "muted small",
      text: `resolves at block ${d.resolutionBlock} · minPool ${d.minPool} · target ${d.target}`,
    });

    card.append(el("span", { class: "mono small", text: d.address }), verdict, oddsLine, meta);

    const actions = el("div", { class: "row" });
    if (d.status === 0) {
      const b = el("button", { text: "decide", data: { act: "decide", addr: d.address } });
      b.onclick = () => void onAct(d.address, "decide");
      actions.append(b);
    }
    if (d.status === 2 && d.passed && !d.executed) {
      const b = el("button", { text: "execute", data: { act: "execute", addr: d.address } });
      b.onclick = () => void onAct(d.address, "execute");
      actions.append(b);
    }
    if (actions.childElementCount > 0) card.append(actions);
    container.append(card);
  }

  addBtn.onclick = () => {
    const v = input.value.trim();
    if (!/^0x[0-9a-fA-F]{40}$/.test(v)) return;
    cfg.futarchy = [...(cfg.futarchy ?? []), v];
    void renderFutarchy(container, cfg, account, browserProvider, onAct);
  };
  void account;
}
