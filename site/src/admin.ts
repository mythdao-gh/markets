// Admin panel: ownership + upgradeability surface for the deployed stack.
// Reads the governance list the launcher writes into config.json (live
// owner/implementation reads on-chain); when the connected wallet IS the
// owner, shows transferOwnership (ownables) and upgradeTo (beacons) forms.
import { BrowserProvider, Contract, JsonRpcProvider, getAddress, isAddress } from "ethers";

export interface GovernanceEntry {
  name: string;
  address: string;
  kind: "ownable" | "beacon";
  owner?: string;
}

const OWNABLE = ["function owner() view returns (address)", "function transferOwnership(address)"];
const BEACON = [
  "function owner() view returns (address)",
  "function transferOwnership(address)",
  "function implementation() view returns (address)",
  "function upgradeTo(address)",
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
    const abi = g.kind === "beacon" ? BEACON : OWNABLE;
    const c = new Contract(g.address, abi, reader);
    let owner = "?", impl = "";
    try {
      owner = getAddress(await c.owner());
      if (g.kind === "beacon") impl = String(await c.implementation());
    } catch {
      owner = "(read failed)";
    }
    const isOwner = account !== null && owner !== "?" && getAddress(account) === getAddress(owner);
    rows.push(`
      <div class="card" data-gov="${g.name}">
        <h4>${g.name} <span class="muted">${g.kind}</span></h4>
        <div class="mono small">${g.address}</div>
        <div>owner: <span class="mono small">${owner}</span>${isOwner ? ' <span class="ok">you</span>' : ""}</div>
        ${impl ? `<div>implementation: <span class="mono small">${impl}</span></div>` : ""}
        ${
          isOwner
            ? `<div class="row">
                <input id="gov-new-${g.name}" placeholder="0x… new ${g.kind === "beacon" ? "implementation" : "owner"}"/>
                <button data-act="transfer" data-name="${g.name}">transfer ownership</button>
                ${g.kind === "beacon" ? `<button data-act="upgrade" data-name="${g.name}">upgrade impl</button>` : ""}
              </div>
              <div id="gov-status-${g.name}" class="muted"></div>`
            : ""
        }
      </div>`);
  }
  container.innerHTML = `<h3>Admin — ownership &amp; upgrades</h3>${rows.join("")}`;

  container.querySelectorAll("button[data-act]").forEach((btn) => {
    (btn as HTMLButtonElement).onclick = async () => {
      const b = btn as HTMLButtonElement;
      const name = b.dataset.name!;
      const act = b.dataset.act!;
      const g = gov.find((x) => x.name === name)!;
      const input = (container.querySelector(`#gov-new-${name}`) as HTMLInputElement).value.trim();
      const status = container.querySelector(`#gov-status-${name}`)!;
      if (!isAddress(input)) {
        status.innerHTML = `<span class="err">✗ bad address</span>`;
        return;
      }
      if (!browserProvider) return;
      try {
        const signer = await browserProvider.getSigner();
        const c = new Contract(g.address, act === "upgrade" ? BEACON : OWNABLE, signer);
        const tx = act === "upgrade" ? await c.upgradeTo(input) : await c.transferOwnership(input);
        status.innerHTML = `<span class="muted">tx ${tx.hash.slice(0, 14)}…</span>`;
        await tx.wait();
        status.innerHTML = `<span class="ok">✓ ${act === "upgrade" ? "implementation upgraded" : "ownership transferred"}</span>`;
      } catch (e) {
        status.innerHTML = `<span class="err">✗ ${e instanceof Error ? e.message.slice(0, 120) : String(e)}</span>`;
      }
    };
  });
}
