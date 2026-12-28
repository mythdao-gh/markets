// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {Test} from "forge-std/Test.sol";
import {UpgradeableBeacon} from "openzeppelin-contracts/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {EventFactory} from "../src/EventFactory.sol";
import {Event} from "../src/Event.sol";
import {OutcomeToken} from "../src/OutcomeToken.sol";
import {FutarchyDecision} from "../src/FutarchyDecision.sol";
import {FutarchyFactory} from "../src/FutarchyFactory.sol";
import {GovernanceExecutor} from "governance/GovernanceExecutor.sol";
import {Committee} from "governance/Committee.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockCredits} from "./mocks/MockCredits.sol";

/// A payee the decision can pay on pass.
contract Bounty {
    uint256 public paid;
    address public last;

    function pay(address to, uint256 amount) external payable {
        paid += amount;
        last = to;
        (bool ok,) = to.call{value: msg.value}("");
        require(ok, "pay");
    }
}

contract FutarchyTest is Test {
    EventFactory factory;
    FutarchyFactory ffactory;
    MockERC20 underlying;
    MockCredits credits;
    address resolver = makeAddr("resolver");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    uint256 constant RB = 1000; // common resolution block T

    function setUp() public {
        underlying = new MockERC20();
        credits = new MockCredits();
        UpgradeableBeacon eventBeacon = new UpgradeableBeacon(address(new Event()), address(this));
        UpgradeableBeacon outcomeBeacon =
            new UpgradeableBeacon(address(new OutcomeToken()), address(this));
        factory = new EventFactory();
        factory.initialize(address(this), eventBeacon, outcomeBeacon);
        factory.setResolverFor(address(underlying), resolver);
        factory.setCreditsFor(address(underlying), address(credits));
        ffactory = new FutarchyFactory(factory);

        underlying.mint(alice, 1_000_000);
        underlying.mint(bob, 1_000_000);
        vm.deal(alice, 100 ether);
        vm.deal(bob, 100 ether);
        // Each Event is a fresh address, so approvals are set per event in
        // `_deposit` (below) rather than once here.
    }

    function _createDecision(uint256 minPool, address target, bytes memory data)
        internal
        returns (FutarchyDecision d, Event passEvent, Event failEvent)
    {
        return _createDecisionValue(minPool, target, 0, data);
    }

    function _createDecisionValue(uint256 minPool, address target, uint256 value, bytes memory data)
        internal
        returns (FutarchyDecision d, Event passEvent, Event failEvent)
    {
        FutarchyFactory.Params memory p = FutarchyFactory.Params({
            underlying: IERC20(address(underlying)),
            resolutionBlock: uint64(RB),
            minPool: minPool,
            target: target,
            value: value,
            data: data,
            passMetadataURI: "pass",
            failMetadataURI: "fail",
            payloadHash: bytes32(0)
        });
        address dec = ffactory.create(p);
        d = FutarchyDecision(payable(dec));
        address passE;
        address failE;
        (passE, failE) = _eventsOf(dec);
        passEvent = Event(passE);
        failEvent = Event(failE);
    }


    /// Read the pass/fail event addresses back from the decision's config.
    function _eventsOf(address dec) internal view returns (address passE, address failE) {
        (bool ok, bytes memory ret) = dec.staticcall(abi.encodeWithSignature("config()"));
        require(ok && ret.length >= 64, "config()");
        (passE, failE) = abi.decode(ret, (address, address));
    }

    /// Deposit `amount` into outcome `k` of `e` from `who` (approval is given).
    function _deposit(Event e, uint8 k, address who, uint256 amount) internal {
        vm.prank(who);
        underlying.approve(address(e), type(uint256).max);
        vm.prank(who);
        e.deposit(k, amount);
    }

    /// Give a market a shape: good and bad real supply.
    function _shape(Event e, uint256 good, uint256 bad) internal {
        if (good > 0) _deposit(e, 0, alice, good);
        if (bad > 0) _deposit(e, 1, bob, bad);
    }

    // ── the odds rule ────────────────────────────────────────────────────

    function testPassesWhenPassOddsExceedFailOdds() public {
        (FutarchyDecision d, Event passEvent, Event failEvent) =
            _createDecision(100, address(0), "");

        // pass market: 80% good. fail market: 30% good. 80% > 30% → pass.
        _shape(passEvent, 800, 200);
        _shape(failEvent, 300, 700);

        vm.roll(RB + 1);
        bool passed = d.decide();
        assertTrue(passed);
        assertEq(uint8(d.status()), uint8(FutarchyDecision.Status.Decided));
        assertEq(d.passGood(), 800);
        assertEq(d.passTotal(), 1000);
        assertEq(d.failGood(), 300);
        assertEq(d.failTotal(), 1000);
    }

    function testRejectsWhenPassOddsAreLower() public {
        (FutarchyDecision d, Event passEvent, Event failEvent) =
            _createDecision(100, address(0), "");

        _shape(passEvent, 300, 700);
        _shape(failEvent, 800, 200);

        vm.roll(RB + 1);
        bool passed = d.decide();
        assertFalse(passed);
        assertEq(uint8(d.status()), uint8(FutarchyDecision.Status.Decided));
    }

    function testThinMarketIsUndecided() public {
        (FutarchyDecision d, Event passEvent, Event failEvent) =
            _createDecision(100, address(0), "");
        // pass market is thin (10 < minPool 100); fail market clears it.
        _shape(passEvent, 10, 0);
        _shape(failEvent, 800, 200);

        vm.roll(RB + 1);
        bool passed = d.decide();
        assertFalse(passed);
        assertEq(uint8(d.status()), uint8(FutarchyDecision.Status.Undecided));

        // Undecided is terminal: deposits closed at T, so the thin market cannot
        // be topped up and decide() cannot be re-run.
        vm.expectRevert();
        d.decide();
    }

    function testOddsAreFrozenAtT() public {
        (FutarchyDecision d, Event passEvent, Event failEvent) =
            _createDecision(100, address(0), "");
        _shape(passEvent, 800, 200);
        _shape(failEvent, 300, 700);

        // After T, deposits are closed by the Event itself, so the odds cannot be
        // moved before deciding.
        vm.roll(RB + 1);
        vm.prank(alice);
        vm.expectRevert(); // DepositsClosed
        passEvent.deposit(1, 1000);

        assertTrue(d.decide());
    }

    function testDecideBeforeTRejected() public {
        (FutarchyDecision d,,) = _createDecision(100, address(0), "");
        vm.expectRevert();
        d.decide();
    }

    function testNoDoubleDecide() public {
        (FutarchyDecision d, Event passEvent, Event failEvent) =
            _createDecision(100, address(0), "");
        _shape(passEvent, 800, 200);
        _shape(failEvent, 300, 700);
        vm.roll(RB + 1);
        d.decide();
        vm.expectRevert();
        d.decide();
    }

    // ── execution ────────────────────────────────────────────────────────

    function testExecutePaysOnceOnPass() public {
        Bounty bounty = new Bounty();
        (FutarchyDecision d, Event passEvent, Event failEvent) = _createDecisionValue(
            100, address(bounty), 1 ether, abi.encodeCall(Bounty.pay, (alice, 1 ether))
        );

        _shape(passEvent, 800, 200);
        _shape(failEvent, 300, 700);
        vm.roll(RB + 1);
        d.decide();

        // fund the decision so it can forward the configured value
        vm.deal(address(d), 1 ether);
        uint256 before = alice.balance;
        d.execute();
        assertEq(alice.balance, before + 1 ether);
        assertTrue(d.executed());

        // cannot execute twice
        vm.expectRevert();
        d.execute();
    }

    function testExecuteRejectedWhenFailed() public {
        Bounty bounty = new Bounty();
        (FutarchyDecision d, Event passEvent, Event failEvent) =
            _createDecision(100, address(bounty), abi.encodeCall(Bounty.pay, (alice, 1 ether)));
        _shape(passEvent, 300, 700);
        _shape(failEvent, 800, 200);
        vm.roll(RB + 1);
        d.decide();
        vm.expectRevert();
        d.execute();
    }

    function testExecuteRejectedBeforeDecision() public {
        Bounty bounty = new Bounty();
        (FutarchyDecision d,,) =
            _createDecision(100, address(bounty), abi.encodeCall(Bounty.pay, (alice, 1 ether)));
        vm.expectRevert();
        d.execute();
    }

    // ── manipulation is a losing trade ───────────────────────────────────

    function testOneSidedDepositMovesOddsButCostsCapital() public {
        (FutarchyDecision d, Event passEvent, Event failEvent) =
            _createDecision(100, address(0), "");
        // Honest prices: pass 40% good, fail 60% good → should FAIL.
        _shape(passEvent, 400, 600);
        _shape(failEvent, 600, 400);

        // A manipulator buys GOOD in the pass market until its odds clear fail's.
        // (400+x)/(1000+x) > 0.6  ⇒  x > 500; put in 600.
        _deposit(passEvent, 0, alice, 600);
        vm.roll(RB + 1);
        bool passed = d.decide();
        // Now it passes: the manipulation is visible in the odds, and the
        // manipulator's capital is locked and lost if wrong.
        assertTrue(passed);
        assertEq(d.passGood(), 1000);
        assertEq(d.passTotal(), 1600);
    }

    // ── factory wiring ───────────────────────────────────────────────────

    function testFactoryCreatesTwoEventsOnTheSameUnderlying() public {
        (FutarchyDecision d, Event passEvent, Event failEvent) =
            _createDecision(100, address(0), "");
        assertEq(address(passEvent.underlying()), address(underlying));
        assertEq(address(failEvent.underlying()), address(underlying));
        assertEq(passEvent.resolutionBlock(), RB);
        assertEq(failEvent.resolutionBlock(), RB);
        assertTrue(address(passEvent) != address(failEvent));
        assertEq(uint8(passEvent.outcomeCount()), 2);
        assertEq(uint8(failEvent.outcomeCount()), 2);
        assertEq(d.ownerOf(), address(this));
    }
}

/// G-3: the futarchy elects a committee and the committee sends transactions.
/// End to end with no privileged key: the passed decision (two conditional
/// markets) releases a GovernanceExecutor batch that calls setRoster; the
/// elected members then sign and execute a transaction.
contract FutarchyElectsCommitteeTest is Test {
    UpgradeableBeacon eventBeacon;
    UpgradeableBeacon outcomeBeacon;
    EventFactory factory;
    FutarchyFactory ffactory;
    GovernanceExecutor exec;
    MockERC20 underlying;
    MockCredits credits;
    CounterTarget counter;
    Committee committee;

    uint256 constant RB = 1000;
    address burner = address(0xB0B);
    uint256 pk1 = 0x1111;
    uint256 pk2 = 0x2222;
    address m1;
    address m2;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        m1 = vm.addr(pk1);
        m2 = vm.addr(pk2);
        underlying = new MockERC20();
        credits = new MockCredits();
        eventBeacon = new UpgradeableBeacon(address(new Event()), address(this));
        outcomeBeacon = new UpgradeableBeacon(address(new OutcomeToken()), address(this));
        factory = new EventFactory();
        factory.initialize(address(this), eventBeacon, outcomeBeacon);
        factory.setResolverFor(address(underlying), makeAddr("resolver"));
        factory.setCreditsFor(address(underlying), address(credits));
        ffactory = new FutarchyFactory(factory);
        exec = new GovernanceExecutor();
        counter = new CounterTarget();
        // Bootstrap committee: a burner holds all weight, so only the futarchy's
        // setRoster can make the committee real.
        Committee.Member[] memory boot = new Committee.Member[](1);
        boot[0] = Committee.Member(burner, 10_000);
        committee = new Committee(address(exec), boot, 5000);
    }

    function _deposit(Event e, uint8 k, address who, uint256 amount) internal {
        vm.prank(who);
        underlying.approve(address(e), type(uint256).max);
        vm.prank(who);
        e.deposit(k, amount);
    }

    function testPassedDecisionElectsCommitteeAndCommitteeSendsATx() public {
        underlying.mint(alice, 1_000_000);
        underlying.mint(bob, 1_000_000);

        // the batch the futarchy authorizes: elect m1(60%) + m2(40%), threshold 6000
        Committee.Member[] memory roster = new Committee.Member[](2);
        roster[0] = Committee.Member(m1, 6000);
        roster[1] = Committee.Member(m2, 4000);
        GovernanceExecutor.Call[] memory cs = new GovernanceExecutor.Call[](1);
        cs[0] = GovernanceExecutor.Call(
            address(committee), 0, abi.encodeCall(Committee.setRoster, (roster, uint16(6000)))
        );
        bytes32 payload = keccak256(abi.encode(cs));

        // create the decision whose payloadHash binds this exact batch
        FutarchyFactory.Params memory p = FutarchyFactory.Params({
            underlying: IERC20(address(underlying)),
            resolutionBlock: uint64(RB),
            minPool: 100,
            target: address(0),
            value: 0,
            data: "",
            passMetadataURI: "pass",
            failMetadataURI: "fail",
            payloadHash: payload
        });
        FutarchyDecision decision = FutarchyDecision(payable(ffactory.create(p)));
        (address passE, address failE) = _eventsOf(address(decision));
        Event passEvent = Event(passE);
        Event failEvent = Event(failE);

        // propose the batch with the decision as its decider
        bytes32 id = exec.propose(address(decision), cs);

        // shape the markets: pass 80% good, fail 30% good -> pass
        _deposit(passEvent, 0, alice, 800);
        _deposit(passEvent, 1, bob, 200);
        _deposit(failEvent, 0, alice, 300);
        _deposit(failEvent, 1, bob, 700);

        // before the markets decide: record reads passed()==false
        vm.roll(RB + 1);
        exec.record(id);
        assertFalse(exec.passedOf(id));

        // decide
        assertTrue(decision.decide());
        exec.record(id);
        assertTrue(exec.passedOf(id));

        // the batch runs: roster elected
        vm.prank(makeAddr("relayer"));
        exec.execute(id);
        assertEq(committee.memberWeight(m1), 6000);
        assertEq(committee.memberWeight(m2), 4000);
        assertEq(committee.thresholdBps(), 6000);

        // the elected committee sends a transaction via weighted signatures
        address[] memory targets = new address[](1);
        uint256[] memory values = new uint256[](1);
        bytes[] memory datas = new bytes[](1);
        targets[0] = address(counter);
        values[0] = 0;
        datas[0] = abi.encodeCall(CounterTarget.bump, ());
        bytes32 callsHash = keccak256(abi.encode(targets, values, datas));
        bytes32 structHash = keccak256(abi.encode(
            keccak256("CommitteeTx(address committee,uint256 chainId,uint256 nonce,bytes32 callsHash)"),
            address(committee), block.chainid, committee.nonce(), callsHash
        ));
        bytes32 domain = keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256("mythdao.committee"), keccak256("1"), block.chainid, address(committee)
        ));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", domain, structHash));
        Committee.Signed[] memory sigs = new Committee.Signed[](2);
        sigs[0] = Committee.Signed(m1, _sig(pk1, digest));
        sigs[1] = Committee.Signed(m2, _sig(pk2, digest));
        vm.prank(makeAddr("relayer2"));
        committee.execute(targets, values, datas, sigs);
        assertEq(counter.n(), 1);

        // a heavier tampered batch is refused: a wrong callsHash has no valid sigs
        datas[0] = abi.encodeCall(CounterTarget.bumpTwice, ());
        vm.expectRevert(abi.encodeWithSelector(Committee.NotEnoughWeight.selector, 0, uint16(6000)));
        committee.execute(targets, values, datas, sigs);
        assertEq(counter.n(), 1);
    }

    function testAPayloadMismatchIsRefused() public {
        underlying.mint(alice, 100_000);
        underlying.mint(bob, 100_000);
        GovernanceExecutor.Call[] memory cs = new GovernanceExecutor.Call[](1);
        cs[0] = GovernanceExecutor.Call(address(counter), 0, abi.encodeCall(CounterTarget.bump, ()));
        // the decision authorizes a *different* batch hash
        FutarchyFactory.Params memory p = FutarchyFactory.Params({
            underlying: IERC20(address(underlying)),
            resolutionBlock: uint64(RB),
            minPool: 100,
            target: address(0),
            value: 0,
            data: "",
            passMetadataURI: "pass",
            failMetadataURI: "fail",
            payloadHash: keccak256("some other batch")
        });
        FutarchyDecision decision = FutarchyDecision(payable(ffactory.create(p)));
        (address passE, address failE) = _eventsOf(address(decision));
        Event passEvent = Event(passE);
        Event failEvent = Event(failE);
        bytes32 id = exec.propose(address(decision), cs);
        _deposit(passEvent, 0, alice, 800);
        _deposit(passEvent, 1, bob, 200);
        _deposit(failEvent, 0, alice, 300);
        _deposit(failEvent, 1, bob, 700);
        vm.roll(RB + 1);
        assertTrue(decision.decide());
        vm.expectRevert();
        exec.record(id);
    }

    function testRevertWhenDecisionFailsToElect() public {
        underlying.mint(alice, 100_000);
        underlying.mint(bob, 100_000);
        Committee.Member[] memory roster = new Committee.Member[](1);
        roster[0] = Committee.Member(m1, 10_000);
        GovernanceExecutor.Call[] memory cs = new GovernanceExecutor.Call[](1);
        cs[0] = GovernanceExecutor.Call(
            address(committee), 0, abi.encodeCall(Committee.setRoster, (roster, uint16(5000)))
        );
        FutarchyFactory.Params memory p = FutarchyFactory.Params({
            underlying: IERC20(address(underlying)),
            resolutionBlock: uint64(RB),
            minPool: 100,
            target: address(0),
            value: 0,
            data: "",
            passMetadataURI: "pass",
            failMetadataURI: "fail",
            payloadHash: keccak256(abi.encode(cs))
        });
        FutarchyDecision decision = FutarchyDecision(payable(ffactory.create(p)));
        (address passE, address failE) = _eventsOf(address(decision));
        Event passEvent = Event(passE);
        Event failEvent = Event(failE);
        bytes32 id = exec.propose(address(decision), cs);
        // pass market 30% good, fail market 80% good -> fail
        _deposit(passEvent, 0, alice, 300);
        _deposit(passEvent, 1, bob, 700);
        _deposit(failEvent, 0, alice, 800);
        _deposit(failEvent, 1, bob, 200);
        vm.roll(RB + 1);
        assertFalse(decision.decide());
        exec.record(id);
        vm.expectRevert(abi.encodeWithSelector(GovernanceExecutor.NotPassed.selector, id));
        exec.execute(id);
        // the roster was never changed
        assertEq(committee.memberWeight(m1), 0);
        assertEq(committee.memberWeight(burner), 10_000);
    }

    function _sig(uint256 pk, bytes32 d) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, d);
        return abi.encodePacked(r, s, v);
    }

    function _eventsOf(address dec) internal view returns (address passE, address failE) {
        (bool ok, bytes memory ret) = dec.staticcall(abi.encodeWithSignature("config()"));
        require(ok && ret.length >= 64, "config()");
        (passE, failE) = abi.decode(ret, (address, address));
    }
}

contract CounterTarget {
    uint256 public n;
    function bump() external {
        n++;
    }
    function bumpTwice() external {
        n += 2;
    }
}
