// Admin panel: ownership + upgradeability surface for the deployed stack.
//
// G-9: the markets stack is a MultiBeacon set (ids markets.Event,
// markets.OutcomeToken, markets.EventFactory, …) whose governance structure
// decides implementation swaps. This panel therefore reads, per entry:
//   - kind "ownable"     → owner() / transferOwnership(next)   (bootstrap keys)
//   - kind "beacon"      → a MultiBeacon: for each id, structureOf(id) → owner()
//                          and setImplementation(id, next, "") when the wallet is
//                          the structure owner
//   - kind "governedProxy" → the proxy identity via readGovernedProxy
// No form stays on the old UpgradeableBeacon `upgradeTo(address)` surface — that
// function does not exist on a MultiBeacon.
import { BrowserProvider, Contract, JsonRpcProvider, getAddress, isAddress } from "ethers";
import { readGovernedProxy } from "./governed";

export interface GovernanceEntry {
  name: string;
  address: string;
  kind: "ownable" | "beacon" | "governedProxy";
  /** ids this governance surface covers (a MultiBeacon set) */
  ids?: string[];
  owner?: string;
}

const OWNABLE = ["function owner() view returns (address)", "function transferOwnership(address)"];
const STRUCTURE = ["function owner() view returns (address)", "function transferOwnership(address)"];
const MULTI_BEACON = [
  "function structureOf(bytes32) view returns (address)",
  "function implementation(bytes32) view returns (address)",
  "function setImplementation(bytes32,address,bytes)",
];
export async function renderAdmin(
  container: HTMLElement,
  cfg: { governance?: GovernanceEntry[]; rpcUrl?: string },
  account: string | null,
  browserProvider: BrowserProvider | null,
): Promise<void> {
  const gov = cfg.governance ?? [];
  if (gov.length === 0) {
    container.innerHTML = "";
    return;
  }
  const reader = browserProvider ?? new JsonRpcProvider(cfg.rpcUrl);
  const rows: string[] = [];
  for (const g of gov) {
    if (g.kind === "beacon") {
      rows.push(await renderBeacon(reader, g, account));
    } else if (g.kind === "governedProxy") {
      rows.push(await renderProxy(reader, g));
    } else {
      rows.push(await renderOwnable(reader, g, account));
    }
  }
  container.innerHTML = `<h3>Admin — ownership &amp; upgrades</h3>${rows.join("")}`;
  wire(container, gov, account, browserProvider);
}

async function renderOwnable(reader: JsonRpcProvider | BrowserProvider, g: GovernanceEntry, account: string | null): Promise<string> {
  const c = new Contract(g.address, OWNABLE, reader);
  let owner = "?";
  try {
    owner = getAddress(await c.owner());
  } catch {
    owner = "(read failed)";
  }
  const isOwner = account !== null && owner !== "?" && getAddress(account) === getAddress(owner);
  return `
    <div class="card" data-gov="${g.name}">
      <h4>${g.name} <span class="muted">ownable</span></h4>
      <div class="mono small">${g.address}</div>
      <div>owner: <span class="mono small">${owner}</span>${isOwner ? ' <span class="ok">you</span>' : ""}</div>
      ${
        isOwner
          ? `<div class="row">
              <input id="gov-new-${g.name}" placeholder="0x… new owner"/>
              <button data-act="transfer" data-name="${g.name}">transfer ownership</button>
            </div><div id="gov-status-${g.name}" class="muted"></div>`
          : ""
      }
    </div>`;
}

type Row = { id: string; structure: string; owner: string; impl: string };

async function beaconRows(reader: JsonRpcProvider | BrowserProvider, g: GovernanceEntry): Promise<Row[]> {
  const b = new Contract(g.address, MULTI_BEACON, reader);
  const ids = g.ids ?? [];
  const out: Row[] = [];
  for (const id of ids) {
    let structure = "0x" + "0".repeat(40);
    let owner = "?";
    let impl = "";
    try {
      structure = getAddress(await b.structureOf(id));
      impl = String(await b.implementation(id));
      owner = getAddress(await new Contract(structure, STRUCTURE, reader).owner());
    } catch {
      owner = "(read failed)";
    }
    out.push({ id, structure, owner, impl });
  }
  return out;
}

async function renderBeacon(reader: JsonRpcProvider | BrowserProvider, g: GovernanceEntry, account: string | null): Promise<string> {
  const rows = await beaconRows(reader, g);
  const html = rows
    .map((r, i) => {
      const mine = account !== null && r.owner !== "?" && r.owner !== "(read failed)" && getAddress(account) === getAddress(r.owner);
      const label = g.ids ? `${g.name}[${i}]` : g.name;
      return `
      <tr>
        <td class="mono small">${r.id}</td>
        <td class="mono small">${r.impl}</td>
        <td class="mono small">${r.owner}</td>
        <td>${mine ? `<input id="gov-new-${label}" placeholder="0x… new implementation"/>
          <button data-act="setImpl" data-name="${g.name}" data-id="${r.id}" data-label="${label}">set implementation</button>` : ""}</td>
      </tr>`;
    })
    .join("");
  return `
    <div class="card" data-gov="${g.name}">
      <h4>${g.name} <span class="muted">MultiBeacon</span></h4>
      <div class="mono small">${g.address}</div>
      <table><tr><th>id</th><th>implementation</th><th>structure owner</th><th></th></tr>${html}</table>
      <div id="gov-status-${g.name}" class="muted"></div>
    </div>`;
}

async function renderProxy(reader: JsonRpcProvider | BrowserProvider, g: GovernanceEntry): Promise<string> {
  const p = await readGovernedProxy(reader as never, g.address);
  return `
    <div class="card" data-gov="${g.name}">
      <h4>${g.name} <span class="muted">governed proxy</span></h4>
      <div class="mono small">${g.address}</div>
      <div>beacon: <span class="mono small">${p.beacon ?? "—"}</span></div>
      <div>id: <span class="mono small">${p.id ?? "—"}</span></div>
      <div>implementation: <span class="mono small">${p.implementation ?? "—"}</span></div>
    </div>`;
}

function wire(
  container: HTMLElement,
  gov: GovernanceEntry[],
  _account: string | null,
  browserProvider: BrowserProvider | null,
): void {
  container.querySelectorAll("button[data-act]").forEach((btn) => {
    (btn as HTMLButtonElement).onclick = async () => {
      const b = btn as HTMLButtonElement;
      const name = b.dataset.name!;
      const act = b.dataset.act!;
      const g = gov.find((x) => x.name === name)!;
      const label = b.dataset.label ?? name;
      const input = (container.querySelector(`#gov-new-${label}`) as HTMLInputElement).value.trim();
      const status = container.querySelector(`#gov-status-${name}`)!;
      if (!isAddress(input)) {
        status.innerHTML = `<span class="err">✗ bad address</span>`;
        return;
      }
      if (!browserProvider) return;
      try {
        const signer = await browserProvider.getSigner();
        let tx;
        if (act === "setImpl") {
          const c = new Contract(g.address, MULTI_BEACON, signer);
          // the structure decides; the proof is empty for an OwnedStructure
          tx = await c.setImplementation(b.dataset.id!, input, "0x");
        } else {
          const c = new Contract(g.address, OWNABLE, signer);
          tx = await c.transferOwnership(input);
        }
        status.innerHTML = `<span class="muted">tx ${tx.hash.slice(0, 14)}…</span>`;
        await tx.wait();
        status.innerHTML = `<span class="ok">✓ ${act === "setImpl" ? "implementation set" : "ownership transferred"}</span>`;
      } catch (e) {
        status.innerHTML = `<span class="err">✗ ${e instanceof Error ? e.message.slice(0, 120) : String(e)}</span>`;
      }
    };
  });
}
