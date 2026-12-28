// The shared read-side helper (G-9): resolve a governed proxy to
// { beacon, id, implementation } — function-first (`beacon()` / `id()`), with the
// ERC-1967 beacon slot / id slot as the fallback, then `beacon.implementation(id)`.
//
// Mirrors eth/utils/governance/js/readGovernedProxy.js. A GovernedProxy answers
// from its storage; a BeaconResolver (in-place UUPS shim) answers from immutables
// — both resolve the same way.

/** ERC-1967 beacon slot: keccak256("eip1967.proxy.beacon") - 1 */
export const BEACON_SLOT = "0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50";
/** id slot: keccak256("mythdao.governance.proxy.id") - 1 */
export const ID_SLOT = "0x273ad80275d806d2a17c7641999a8951a95d241e7e54799abc66fbb30e240cae";

const BEACON_SEL = "0x59659e90"; // beacon()
const ID_SEL = "0xaf640d0f"; // id()
const IMPL_ID_SEL = "0x53c41dea"; // implementation(bytes32)

export type GovernedProxyRead = {
  beacon: string | null;
  id: string | null;
  implementation: string | null;
  isProxy: boolean;
};

type ReadProvider = {
  call(tx: { to: string; data: string }): Promise<string>;
  getStorage?(addr: string, slot: string): Promise<string>;
  getStorageAt?(addr: string, slot: string): Promise<string>;
  request?(args: { method: string; params: unknown[] }): Promise<string>;
};

const asAddress = (word: unknown): string | null => {
  if (!word || typeof word !== "string" || word === "0x") return null;
  const h = "0x" + word.slice(-40);
  return /^0x0{40}$/.test(h) ? null : h;
};

export async function readGovernedProxy(provider: ReadProvider, addr: string): Promise<GovernedProxyRead> {
  const call = async (to: string, data: string): Promise<string | null> => {
    try {
      return await provider.call({ to, data });
    } catch {
      return null;
    }
  };
  const storage = async (slot: string): Promise<string | null> => {
    try {
      if (provider.getStorage) return await provider.getStorage(addr, slot);
      if (provider.getStorageAt) return await provider.getStorageAt(addr, slot);
      if (provider.request) {
        return await provider.request({ method: "eth_getStorageAt", params: [addr, slot, "latest"] });
      }
      return null;
    } catch {
      return null;
    }
  };

  let beacon = asAddress(await call(addr, BEACON_SEL));
  const idWord = await call(addr, ID_SEL);
  let id: string | null = idWord && !/^0x0{64}$/.test(idWord) ? idWord : null;
  if (!beacon) {
    beacon = asAddress(await storage(BEACON_SLOT));
    if (!beacon) return { beacon: null, id: null, implementation: null, isProxy: false };
    if (id === null) {
      const iw = await storage(ID_SLOT);
      id = iw && !/^0x0{64}$/.test(iw) ? iw : null;
    }
  }
  const implWord = await call(beacon, IMPL_ID_SEL + (id ? id.slice(2) : "0".repeat(64)));
  return { beacon, id, implementation: asAddress(implWord), isProxy: true };
}
