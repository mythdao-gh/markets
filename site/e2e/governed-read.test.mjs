// The G-9 read helper: function-first beacon()/id(), slot fallback, then
// beacon.implementation(id). Tested against a stub provider so it runs without a chain.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readGovernedProxy, BEACON_SLOT, ID_SLOT } from "../src/governed.ts";

const BEACON = "0x" + "aa".repeat(20);
const ID = "0x" + "11".repeat(32);
const IMPL = "0x" + "bb".repeat(20);
const addr = "0x" + "cc".repeat(20);

function stub({ call = {}, storage = {} }) {
  return {
    async call({ to, data }) {
      const key = `${to.toLowerCase()}:${data.slice(0, 10)}`;
      if (key in call) return call[key];
      throw new Error("no code");
    },
    async getStorage(a, slot) {
      if (slot in storage) return storage[slot];
      return "0x" + "00".repeat(32);
    },
  };
}

const word = (a) => "0x" + "00".repeat(12) + a.slice(2);

test("function-first: beacon()/id() answer, no storage read", async () => {
  const p = stub({
    call: {
      [`${addr.toLowerCase()}:0x59659e90`]: word(BEACON),
      [`${addr.toLowerCase()}:0xaf640d0f`]: ID,
      [`${BEACON.toLowerCase()}:0x53c41dea`]: word(IMPL),
    },
  });
  const g = await readGovernedProxy(p, addr);
  assert.equal(g.isProxy, true);
  assert.equal(g.beacon.toLowerCase(), BEACON.toLowerCase());
  assert.equal(g.id, ID);
  assert.equal(g.implementation.toLowerCase(), IMPL.toLowerCase());
});

test("slot fallback: a resolver/proxy that only answers from storage still resolves", async () => {
  // no function answers; the beacon slot + id slot carry the values
  const p = stub({ storage: { [BEACON_SLOT]: word(BEACON), [ID_SLOT]: ID } });
  // implementation(bytes32) must answer on the beacon
  p.call = async ({ to, data }) =>
    to.toLowerCase() === BEACON.toLowerCase() && data.startsWith("0x53c41dea") ? word(IMPL) : (() => { throw new Error("no"); })();
  const g = await readGovernedProxy(p, addr);
  assert.equal(g.isProxy, true);
  assert.equal(g.beacon.toLowerCase(), BEACON.toLowerCase());
  assert.equal(g.id, ID);
  assert.equal(g.implementation.toLowerCase(), IMPL.toLowerCase());
});

test("a plain contract is reported as not a proxy", async () => {
  const p = stub({});
  const g = await readGovernedProxy(p, addr);
  assert.equal(g.isProxy, false);
  assert.equal(g.beacon, null);
  assert.equal(g.implementation, null);
});
