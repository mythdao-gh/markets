// Consumer adoption proof: the markets user sequence (welcome credits →
// convert to fake → approve → deposit) executed as ONE GKE1 flow through
// contract-api's executeFlow — the flow machinery driving a real consumer.
import { spawn, execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { JsonRpcProvider, Wallet, Contract, ContractFactory } from "ethers";
import { executeFlow } from "@mythdao/contract-api";

const ROOT = new URL("../..", import.meta.url).pathname;
const PORT = 8400 + (process.pid % 180) + 400;
const RPC = `http://127.0.0.1:${PORT}`;
const KEY = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80";
const ME = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266";
const ANVIL = "/opt/homebrew/bin/anvil";
const FORGE = "/opt/homebrew/bin/forge";

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function waitRpc() {
  for (let i = 0; i < 100; i++) {
    try {
      const p = new JsonRpcProvider(RPC);
      const count = await p.getTransactionCount(ME);
      if (count === 0) return; // zombie-server guard
    } catch { /* not up */ }
    await sleep(100);
  }
  throw new Error("anvil never came up fresh");
}
const assert = (c, msg) => { if (!c) throw new Error(`assert: ${msg}`); };

async function main() {
  const anvil = spawn(ANVIL, ["--port", String(PORT), "--silent"], { stdio: "ignore" });
  try {
    await waitRpc();
    const art = JSON.parse(readFileSync(`${ROOT}/out/MockERC20.sol/MockERC20.json`, "utf8"));
    let provider = new JsonRpcProvider(RPC);
    const wallet = new Wallet(KEY, provider);
    // this anvil build's "pending" nonce lags behind "latest" (breaks ethers'
    // default lookup after a forge broadcast) — always pin nonce from latest.
    const send = async (tx) => {
      // raw RPC: ethers' JsonRpcProvider caches latest-nonce within a poll
      // cycle, which double-issues nonces when a prior send just mined.
      const raw = await (await fetch(RPC, { method: "POST", headers: { "content-type": "application/json" },
        body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_getTransactionCount", params: [ME, "latest"] }) })).json();
      const nonce = Number(BigInt(raw.result));
      return wallet.sendTransaction({ ...tx, nonce });
    };
    const mockDeploy = await send({ data: art.bytecode.object });
    await mockDeploy.wait();
    const underlying = (await provider.getTransactionReceipt(mockDeploy.hash)).contractAddress;
    execFileSync(FORGE, ["script", "script/Deploy.s.sol", "--rpc-url", RPC, "--broadcast", "--private-key", KEY], {
      cwd: ROOT, env: { ...process.env, UNDERLYING: underlying }, stdio: "pipe",
    });
    const cfg = JSON.parse(readFileSync(`${ROOT}/site/public/config.deployed.json`, "utf8"));
    // ethers' polling provider caches `latest`; the forge broadcast landed in
    // blocks this provider hasn't polled — rebuild it so nonces are current.
    provider = new JsonRpcProvider(RPC);

    const factoryIface = ["function createEvent(address underlying, uint8 outcomes, uint256 resolutionBlock, string metadataURI) returns (address, address[])",
      "function eventAt(uint256) view returns (address)"];
    const factory = new Contract(cfg.factory, factoryIface, provider);
    const block = await provider.getBlockNumber();
    const createData = new (await import("ethers")).Interface(factoryIface).encodeFunctionData("createEvent", [underlying, 2, block + 40, "e2e://flow"]);
    await (await send({ to: cfg.factory, data: createData })).wait();
    const eventAddr = await factory.eventAt(0);

    // test setup (not user flow): mint underlying
    const mintData = new (await import("ethers")).Interface(["function mint(address,uint256)"]).encodeFunctionData("mint", [ME, 4000n]);
    await (await send({ to: underlying, data: mintData })).wait();

    // === THE FLOW: one GKE1 program for the whole user sequence ===
    const flow = [
      { kind: "call", to: cfg.credits, data: { $abi: "claimWelcome()", args: [] } },
      { kind: "call", to: cfg.credits, data: { $abi: "convertToFake(address,uint8,uint256)", args: [eventAddr, 0, "<amount:credits>"] } },
      { kind: "call", to: underlying, data: { $abi: "approve(address,uint256)", args: [eventAddr, "<amount:wager>"] } },
      { kind: "call", to: eventAddr, data: { $abi: "deposit(uint8,uint256)", args: [1, "<amount:wager>"] } },
    ];
    const host = {
      async sendTransaction(tx) {
        const resp = await send(tx);
        await resp.wait();
        return resp.hash;
      },
      async signTypedData() { throw new Error("no sign steps in this flow"); },
    };
    const results = [];
    for await (const ev of executeFlow(flow, { me: ME, amounts: { credits: 500n, wager: 1000n } }, host)) {
      if (ev.type === "executed") results.push(ev.txHash);
    }
    assert(results.length === 4, "all four steps executed");

    const t0 = new Contract(await new Contract(eventAddr, ["function outcomeToken(uint8) view returns (address)"], provider).outcomeToken(0),
      ["function fakeOf(address) view returns (uint256)"], provider);
    const t1 = new Contract(await new Contract(eventAddr, ["function outcomeToken(uint8) view returns (address)"], provider).outcomeToken(1),
      ["function realOf(address) view returns (uint256)"], provider);
    assert((await t0.fakeOf(ME)) === 500n, "fake credits converted via flow");
    assert((await t1.realOf(ME)) === 1000n, "wager deposited via flow");
    console.log("flow-integration: OK — 4-step GKE1 flow executed on-chain (credits→convert→approve→deposit)");
  } finally {
    anvil.kill();
  }
}

main().catch((e) => { console.error("FAILED:", e.message ?? e); process.exit(1); });
