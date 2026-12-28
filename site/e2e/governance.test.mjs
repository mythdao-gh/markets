// Governance e2e: launch autonomously (mnemonic → anvil), then exercise the
// ownership surface the admin UI drives: transferOwnership on an ownable +
// beacon upgradeTo with a new implementation.
import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import { JsonRpcProvider, Wallet, Contract, ContractFactory } from "ethers";
import { execFileSync } from "node:child_process";
import { existsSync } from "node:fs";

const PORT = 8400 + (process.pid % 180) + 1300;
const RPC = `http://127.0.0.1:${PORT}`;
const KEY = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80";
const ME = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266";
const NEW_OWNER = "0x70997970C51812dc3A010C7d01b50e0d17dc79C8"; // account 1

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const assert = (c, msg) => { if (!c) throw new Error(`assert: ${msg}`); };

const anvil = spawn("anvil", ["--port", String(PORT), "--silent"], { stdio: "ignore" });
try {
  for (let i = 0; i < 50; i++) {
    try { await new JsonRpcProvider(RPC).getBlockNumber(); break; } catch { await sleep(200); }
  }
  // autonomous launch: mnemonic in env, no prompts.
  // The launcher lives in eth-utils, which is a sibling directory (`../utils`)
  // in the eth superproject but not in a standalone markets worktree — resolve
  // it from UTILS_DIR or `../utils`, and fail loudly if neither has it.
  const marketsRoot = new URL("..", import.meta.url).pathname.replace(/\/site\/$/, "/");
  const candidates = [process.env.UTILS_DIR, `${marketsRoot}../utils`].filter(Boolean);
  const utilsDir = candidates.find((d) => existsSync(`${d}/launch/src/cli.js`));
  if (!utilsDir) {
    throw new Error(`launch CLI not found; set UTILS_DIR (checked: ${candidates.join(", ")})`);
  }
  execFileSync("node", [`${utilsDir}/launch/src/cli.js`, "launch.spec.json", "--rpc", RPC], {
    cwd: marketsRoot,
    env: { ...process.env, DEPLOY_MNEMONIC: "test test test test test test test test test test test junk" },
    stdio: ["ignore", "pipe", "inherit"],
  });
  const cfg = JSON.parse(readFileSync(new URL("../public/config.json", import.meta.url), "utf8"));
  assert(cfg.governance?.length === 5, "governance list written to config");

  const provider = new JsonRpcProvider(RPC);
  const wallet = new Wallet(KEY, provider);
  // raw-RPC nonces: ethers' provider caches latest within a poll cycle and
  // this anvil's pending tag lags (both bit us here)
  const rawNonce = async () => {
    const r = await (await fetch(RPC, { method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_getTransactionCount", params: [ME, "latest"] }) })).json();
    return Number(BigInt(r.result));
  };
  const gov = Object.fromEntries(cfg.governance.map((g) => [g.name, g]));
  for (const g of cfg.governance) assert(g.owner === ME, `${g.name} owned by deployer`);

  // ownable transfer
  const factory = new Contract(gov.factory.address, ["function owner() view returns (address)", "function transferOwnership(address)"], wallet);
  await (await factory.transferOwnership(NEW_OWNER, { nonce: await rawNonce() })).wait();
  assert((await factory.owner()) === NEW_OWNER, "factory ownership transferred");

  // beacon upgrade: deploy a new Event impl and point the beacon at it
  const art = JSON.parse(readFileSync(new URL("../../out/Event.sol/Event.json", import.meta.url), "utf8"));
  const implDeploy = await new ContractFactory(art.abi, art.bytecode.object, wallet).deploy({ nonce: await rawNonce() });
  const impl = await implDeploy.waitForDeployment();
  const beacon = new Contract(gov.eventBeacon.address, [
    "function implementation() view returns (address)", "function upgradeTo(address)",
    "function owner() view returns (address)",
  ], wallet);
  const newImpl = await impl.getAddress();
  await (await beacon.upgradeTo(newImpl, { nonce: await rawNonce() })).wait();
  assert(String(await beacon.implementation()) === newImpl, "beacon upgraded");

  console.log("governance e2e: PASS (launch + transferOwnership + beacon upgrade)");
} finally {
  anvil.kill();
}
