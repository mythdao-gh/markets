// F-3 e2e: the futarchy readout the dApp renders, against a fresh anvil.
//
// Deploys the markets stack, creates two FutarchyDecisions via FutarchyFactory,
// shapes both conditional markets, rolls past the resolution block, decides —
// then asserts the panel's readers (`readDecision`, `pct`, `verdictText`) report
// what happened. One decision passes, one fails, so both verdicts are checked.
import { spawn, execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { JsonRpcProvider, Wallet, Contract, ContractFactory, NonceManager } from "ethers";
import { readDecision, pct, verdictText } from "../src/futarchy.ts";

const ROOT = new URL("../..", import.meta.url).pathname.replace(/\/$/, "");
const PORT = 8700 + (process.pid % 180);
const RPC = `http://127.0.0.1:${PORT}`;
const KEY = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80";
const ANVIL = "/opt/homebrew/bin/anvil";
const FORGE = "/opt/homebrew/bin/forge";

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const assert = (c, msg) => {
  if (!c) throw new Error(`assert: ${msg}`);
};

/// Advance the chain by `n` empty blocks (anvil evm_mine).
async function mine(n) {
  for (let i = 0; i < n; i++) {
    await fetch(RPC, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "evm_mine", params: [] }),
    });
  }
}

let step = "init";
async function main() {
  const anvil = spawn(ANVIL, ["--port", String(PORT), "--silent"], { stdio: "ignore" });
  try {
    let up = false;
    for (let i = 0; i < 60 && !up; i++) {
      try {
        await new JsonRpcProvider(RPC).getBlockNumber();
        up = true;
      } catch {
        await sleep(200);
      }
    }
    if (!up) throw new Error("anvil did not start");

    step = "deploy";
    const art = JSON.parse(readFileSync(`${ROOT}/out/MockERC20.sol/MockERC20.json`, "utf8"));
    const me0 = new NonceManager(new Wallet(KEY, new JsonRpcProvider(RPC)));
    const mock = await new ContractFactory(art.abi, art.bytecode.object, me0).deploy();
    await mock.waitForDeployment();
    const underlying = await mock.getAddress();
    execFileSync(FORGE, ["script", "script/Deploy.s.sol", "--rpc-url", RPC, "--broadcast", "--private-key", KEY], {
      cwd: ROOT,
      env: { ...process.env, UNDERLYING: underlying },
      stdio: "pipe",
    });
    const cfg = JSON.parse(readFileSync(`${ROOT}/site/public/config.deployed.json`, "utf8"));

    const provider = new JsonRpcProvider(RPC);
    const me = new NonceManager(new Wallet(KEY, provider));
    const meAddr = await me.getAddress();
    const block = await provider.getBlockNumber();
    const T = block + 40;

    step = "deploy-futarchy-factory";
    const ffArt = JSON.parse(readFileSync(`${ROOT}/out/FutarchyFactory.sol/FutarchyFactory.json`, "utf8"));
    const ff = await new ContractFactory(ffArt.abi, ffArt.bytecode.object, me).deploy(cfg.factory);
    await ff.waitForDeployment();

    const u = new Contract(underlying, ["function approve(address,uint256) returns (bool)", "function mint(address,uint256)"], me);
    await (await u.mint(meAddr, 10_000_000)).wait();

    const decisionIface = [
      "function decide() returns (bool)",
      "function execute()",
      "function config() view returns (address passEvent,address failEvent,uint64 resolutionBlock,uint256 minPool,address target,uint256 value,bytes data,bytes32 payloadHash)",
      "function passed() view returns (bool)",
    ];
    const evtIface = ["function deposit(uint8,uint256)"];

    const create = async (tag) => {
      const tx = await ff.create({
        underlying,
        resolutionBlock: T,
        minPool: 100n,
        target: "0x0000000000000000000000000000000000000001",
        value: 0n,
        data: "0x",
        passMetadataURI: `pass-${tag}`,
        failMetadataURI: `fail-${tag}`,
        payloadHash: "0x" + "00".repeat(32), // unbound: this decision does not authorize an executor batch
      });
      const rc = await tx.wait();
      // Read the decision address from THIS receipt's log, not a global query.
      const parsed = rc.logs
        .map((l) => { try { return ff.interface.parseLog(l); } catch { return null; } })
        .filter((x) => x && x.name === "FutarchyCreated");
      assert(parsed.length === 1, `one FutarchyCreated in tx (got ${parsed.length})`);
      const decision = parsed[0].args.decision;
      const conf = await new Contract(decision, decisionIface, me).config();
      return { decision, passEvent: conf[0], failEvent: conf[1] };
    };

    const shape = async (event, outcome, amount) => {
      await (await u.approve(event, amount)).wait();
      await (await new Contract(event, evtIface, me).deposit(outcome, amount)).wait();
    };

    step = "create-pass";
    const passD = await create("pass");
    step = "create-fail";
    const failD = await create("fail");

    step = "shape-pass-decision";
    await shape(passD.passEvent, 0, 800); // pass market 80% good
    await shape(passD.passEvent, 1, 200);
    await shape(passD.failEvent, 0, 300); // fail market 30% good
    await shape(passD.failEvent, 1, 700);

    step = "shape-fail-decision";
    await shape(failD.passEvent, 0, 300); // pass market 30% good
    await shape(failD.passEvent, 1, 700);
    await shape(failD.failEvent, 0, 800); // fail market 80% good
    await shape(failD.failEvent, 1, 200);

    step = "decide";
    await mine(45);
    await (await new Contract(passD.decision, decisionIface, me).decide()).wait();
    await (await new Contract(failD.decision, decisionIface, me).decide()).wait();

    // ── the readout the dApp renders ────────────────────────────────────
    step = "read-decision";
    const a = await readDecision(provider, passD.decision);
    assert(a.status === 2, `pass decision status Decided (got ${a.status})`);
    assert(a.passed === true, "pass decision passed");
    assert(a.passGood === 800n && a.passTotal === 1000n, "pass odds frozen at 800/1000");
    assert(a.failGood === 300n && a.failTotal === 1000n, "fail odds frozen at 300/1000");
    assert(a.passMeta === "pass-pass", `pass market metadata (got ${a.passMeta})`);
    assert(a.failMeta === "fail-pass", `fail market metadata (got ${a.failMeta})`);
    assert(pct(a.passGood, a.passTotal) === "80.00%", `pct pass (got ${pct(a.passGood, a.passTotal)})`);
    assert(pct(a.failGood, a.failTotal) === "30.00%", `pct fail (got ${pct(a.failGood, a.failTotal)})`);
    assert(verdictText(a) === "PASSED", `verdict text (got ${verdictText(a)})`);

    const b = await readDecision(provider, failD.decision);
    assert(b.status === 2 && b.passed === false, "fail decision rejected");
    assert(verdictText(b) === "REJECTED", `verdict text (got ${verdictText(b)})`);

    step = "execute";
    await (await new Contract(passD.decision, decisionIface, me).execute()).wait();
    const a2 = await readDecision(provider, passD.decision);
    assert(a2.executed === true, "pass decision executed");
    assert(verdictText(a2) === "PASSED (executed)", `verdict text after execute (got ${verdictText(a2)})`);

    console.log("futarchy e2e: OK");
  } catch (e) {
    console.error(`FAILED at step "${step}":`, e);
    process.exitCode = 1;
  } finally {
    anvil.kill();
  }
}

main();
