// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Changeme} from "../../src/Changeme.sol";
import {IntakeAdapter} from "../../src/intake/IntakeAdapter.sol";
import {WishReceipt} from "../../src/receipt/WishReceipt.sol";
import {MockIMD, MockIntake} from "../intake/IntakeMocks.sol";

contract MockENS {
    address private _resolver;

    function setResolver(address value) external {
        _resolver = value;
    }

    function resolver(bytes32 node) external view returns (address) {
        require(node == 0xc6b13660620ed6a877c2494c7be2cdfdd507666f344d3c004656e51cb7fe5fc8);
        return _resolver;
    }
}

contract MockResolver {
    bytes private _hash;

    function setContenthash(bytes memory value) external {
        _hash = value;
    }

    function contenthash(bytes32 node) external view returns (bytes memory) {
        require(node == 0xc6b13660620ed6a877c2494c7be2cdfdd507666f344d3c004656e51cb7fe5fc8);
        return _hash;
    }
}

abstract contract RoundFixture is Test {
    uint256 internal constant MIN = 0.1 ether;
    uint256 internal constant PRICE = 0.5 ether;
    address internal constant TREASURY = address(0x7EA5);
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);
    address internal constant CAROL = address(0xCA401);
    uint256 internal constant INITIAL = 1_000 ether;
    string internal constant JOB_1 = "96e40e32-6d88-4974-a740-5aeacb08e4fa";
    string internal constant JOB_2 = "0b1c2d3e-4f50-4617-8899-aabbccddeeff";

    Changeme internal site;
    MockIMD internal imd;
    MockIntake internal intake;
    MockResolver internal resolver;

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        site = new Changeme();
        vm.etch(site.IMD(), address(new MockIMD()).code);
        vm.etch(site.INTAKE(), address(new MockIntake()).code);
        vm.etch(site.ENS(), address(new MockENS()).code);
        resolver = new MockResolver();
        MockENS(site.ENS()).setResolver(address(resolver));
        intake = MockIntake(site.INTAKE());
        imd = MockIMD(site.IMD());
        intake.setPayTo(TREASURY);
        intake.setPrice(site.ACTION_OPEN(), site.IMD(), PRICE);
        intake.setPrice(site.ACTION_CONTINUE(), site.IMD(), PRICE);
        _giveIMD(ALICE);
        _giveIMD(BOB);
        _giveIMD(CAROL);
    }

    function _giveIMD(address who) internal {
        imd.mint(who, INITIAL);
        vm.prank(who);
        imd.approve(address(site), type(uint256).max);
    }

    function _send(address who) internal returns (uint256 roundId, uint256 tokenId, bytes32 requestId) {
        vm.prank(who);
        return site.sendNow("make it blue!", PRICE);
    }

    function _fund(address who, uint256 amount) internal returns (uint256 roundId, uint256 tokenId) {
        vm.prank(who);
        return site.fund("more clouds.", amount);
    }

    function _result(string memory jobId) internal pure returns (bytes memory) {
        return abi.encodePacked('{"complete":true,"jobId":"', jobId, '","projectId":"', JOB_1, '","state":"completed"}');
    }

    function _cid(uint256 digest) internal pure returns (bytes memory) {
        return abi.encodePacked(hex"e30101701220", bytes32(digest));
    }

    function _deliver(bytes32 requestId, bytes memory document) internal returns (bool) {
        string memory uri = "ipfs://bafytest/result.json";
        return intake.complete(requestId, 0, keccak256(document), uri, abi.encode(requestId, keccak256(document), uri));
    }

    function _fail(bytes32 requestId) internal returns (bool) {
        return intake.complete(
            requestId, 2, bytes32(0), "", abi.encode(requestId, uint8(2), bytes32("failed"), uint16(0), uint16(0), "")
        );
    }
}

contract ChangemeTest is RoundFixture {
    function testSendNowAndContinueThroughSharedFunding() public {
        (uint256 first, uint256 token, bytes32 request) = _send(ALICE);
        assertTrue(site.busy());
        assertEq(site.name(), "changeme");
        assertEq(site.symbol(), "CHANGE");
        assertEq(site.ownerOf(token), ALICE);
        assertEq(site.receipt(token).roundId, first);
        assertEq(site.receipt(token).wish, "make it blue!");
        assertEq(intake.lastAction(), site.ACTION_OPEN());
        assertEq(vm.parseJsonString(string(intake.lastBody()), ".ipfs"), "made-by-chat");
        assertEq(imd.balanceOf(ALICE), INITIAL - PRICE);
        assertEq(imd.allowance(address(site), address(intake)), 0);

        (uint256 queued,) = _fund(BOB, PRICE);
        assertEq(site.queueHead(), queued);
        assertEq(imd.balanceOf(address(site)), PRICE);
        vm.expectRevert(Changeme.Busy.selector);
        site.sendNow("too soon", PRICE);

        bytes memory document = _result(JOB_1);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(IntakeAdapter.NotIntake.selector, ALICE));
        site.onIntakeResult(request, keccak256(document), "spoof");
        assertTrue(_deliver(request, document));
        assertLt(intake.lastGasUsed(), 200_000);
        resolver.setContenthash(_cid(1));
        vm.expectPartialRevert(IntakeAdapter.ResultHashMismatch.selector);
        site.confirmVersion(request, _result(JOB_2));
        assertEq(site.confirmVersion(request, document), 1);
        assertFalse(site.busy());
        assertEq(site.newestJobId(), JOB_1);

        bytes32 continuation = site.dispatch(queued, 0);
        assertEq(intake.lastAction(), site.ACTION_CONTINUE());
        assertTrue(vm.parseJsonBool(string(intake.lastBody()), ".ipfs"));
        assertEq(vm.parseJsonString(string(intake.lastBody()), ".parentJobId"), JOB_1);
        assertEq(site.version(1).contenthash, _cid(1));
        assertEq(site.version(1).requestId, request);
        assertEq(site.round(queued).tokenIds.length, 1);
        assertEq(site.reservedIMD(), 0);
        assertEq(imd.balanceOf(TREASURY), 2 * PRICE);

        assertTrue(_deliver(continuation, _result(JOB_2)));
        resolver.setContenthash(_cid(2));
        assertEq(site.confirmVersion(continuation, _result(JOB_2)), 2);
        assertEq(site.version(1).roundId, first);
        assertEq(site.version(1).contenthash, _cid(1));
        assertEq(site.version(2).contenthash, _cid(2));
        assertEq(site.version(2).roundId, queued);
        assertEq(site.newestJobRequest(), continuation);
    }

    function testAuthenticDocumentCannotOpenDifferentProjectOrReplayJobId() public {
        (uint256 roundId,, bytes32 requestId) = _send(ALICE);
        assertTrue(_deliver(requestId, _result(JOB_2)));
        resolver.setContenthash(_cid(1));
        vm.expectRevert(Changeme.OpenProjectMismatch.selector);
        site.confirmVersion(requestId, _result(JOB_2));
        assertEq(site.projectId(), "");
        vm.warp(site.round(roundId).skipAt);
        site.skip(roundId);

        (,, requestId) = _send(ALICE);
        assertTrue(_deliver(requestId, _result(JOB_1)));
        resolver.setContenthash(_cid(2));
        site.confirmVersion(requestId, _result(JOB_1));

        (,, bytes32 repeated) = _send(BOB);
        assertTrue(_deliver(repeated, _result(JOB_1)));
        resolver.setContenthash(_cid(3));
        vm.expectRevert(abi.encodeWithSelector(Changeme.JobAlreadyRecorded.selector, keccak256(bytes(JOB_1))));
        site.confirmVersion(repeated, _result(JOB_1));
        assertEq(site.latestVersionId(), 1);
        assertEq(site.newestJobRequest(), requestId);
    }

    function testThresholdUsesFifoAndRefundGoesToOriginalContributor() public {
        (uint256 roundId, uint256 first) = _fund(ALICE, 0.3 ether);
        (, uint256 second) = _fund(BOB, 0.3 ether);
        assertEq(site.activeRoundId(), roundId);
        assertEq(site.queueHead(), 0);
        assertEq(site.round(roundId).depositsSpent, PRICE);
        assertEq(site.refundable(first), 0);
        assertEq(site.refundable(second), MIN);
        vm.prank(BOB);
        site.transferFrom(BOB, CAROL, second);

        vm.prank(CAROL);
        assertEq(site.claimRefund(second), MIN);
        assertEq(imd.balanceOf(BOB), INITIAL - 0.2 ether);
        assertEq(imd.balanceOf(CAROL), INITIAL);
        assertEq(site.ownerOf(second), CAROL);
        assertEq(site.receipt(second).contributor, BOB);
        assertEq(site.reservedIMD(), 0);
        vm.expectRevert(Changeme.NoRefund.selector);
        site.claimRefund(second);
    }

    function testPriceRiseCannotUseOldApprovalOrLaterFunds() public {
        (uint256 first,) = _fund(BOB, 0.4 ether);
        intake.setPrice(site.ACTION_OPEN(), site.IMD(), 0.8 ether);
        vm.prank(ALICE);
        vm.expectPartialRevert(IntakeAdapter.PriceAboveLimit.selector);
        site.sendNow("a cloud", PRICE);
        assertEq(imd.balanceOf(ALICE), INITIAL);
        assertEq(site.totalSupply(), 1);
        vm.prank(ALICE);
        vm.expectPartialRevert(Changeme.ShortfallAboveLimit.selector);
        site.dispatch(first, 0.39 ether);
        vm.prank(ALICE);
        site.dispatch(first, 0.5 ether);
        assertEq(imd.balanceOf(ALICE), INITIAL - 0.4 ether);
        assertEq(site.totalSupply(), 1);
        assertEq(imd.balanceOf(TREASURY), 0.8 ether);
        assertEq(imd.allowance(address(site), address(intake)), 0);
    }

    function testPriceDropTriggersExactOrderAndEarlierDepositCanBePartiallyRefunded() public {
        (uint256 first, uint256 alice) = _fund(ALICE, 0.4 ether);
        intake.setPrice(site.ACTION_OPEN(), site.IMD(), 0.25 ether);
        (, uint256 bob) = _fund(BOB, MIN);
        assertEq(site.activeRoundId(), first);
        assertEq(site.refundable(alice), 0.15 ether);
        assertEq(site.refundable(bob), MIN);
        assertEq(imd.balanceOf(TREASURY), 0.25 ether);
        assertEq(imd.balanceOf(address(site)), 0.25 ether);
    }

    function testSkipIsStickyAcrossRetriesAndPreservesLaterRound() public {
        (uint256 first,, bytes32 original) = _send(ALICE);
        (uint256 later,) = _fund(BOB, PRICE);
        uint256 deadline = site.round(first).skipAt;
        vm.warp(deadline - 1);
        vm.expectRevert(abi.encodeWithSelector(IntakeAdapter.TooEarly.selector, deadline));
        site.skip(first);
        vm.expectRevert(abi.encodeWithSelector(IntakeAdapter.TooEarly.selector, deadline));
        site.retry(original, PRICE);
        vm.warp(deadline);
        vm.prank(CAROL);
        bytes32 replacement = site.retry(original, PRICE);
        assertEq(site.round(first).skipAt, deadline);
        assertEq(imd.balanceOf(CAROL), INITIAL - PRICE);
        assertEq(site.totalSupply(), 2);
        vm.expectPartialRevert(IntakeAdapter.TooEarly.selector);
        site.retry(replacement, PRICE);

        intake.setPrice(site.ACTION_OPEN(), site.IMD(), 0);
        vm.prank(BOB);
        site.skip(first);
        assertFalse(site.busy());
        assertEq(site.queueHead(), later);
        assertEq(site.reservedIMD(), PRICE);
        assertEq(imd.balanceOf(address(site)), PRICE);
        (Changeme.AttemptState state,,) = site.attempts(original);
        assertEq(uint256(state), uint256(Changeme.AttemptState.Superseded));
        (state,,) = site.attempts(replacement);
        assertEq(uint256(state), uint256(Changeme.AttemptState.Skipped));

        intake.setPrice(site.ACTION_OPEN(), site.IMD(), PRICE);
        bytes32 next = site.dispatch(later, 0);
        assertTrue(_deliver(original, _result(JOB_1)));
        assertTrue(_fail(replacement));
        assertLt(intake.lastGasUsed(), 200_000);
        vm.expectPartialRevert(Changeme.WrongAttempt.selector);
        site.confirmVersion(original, _result(JOB_1));
        vm.prank(address(intake));
        vm.expectPartialRevert(IntakeAdapter.UnexpectedStatus.selector);
        site.onIntakeResult(original, keccak256(_result(JOB_1)), "duplicate");
        assertEq(site.activeRoundId(), later);
        assertEq(site.round(later).requestId, next);
        assertEq(site.newestJobId(), "");
        assertEq(site.latestVersionId(), 0);
    }

    function testPreviousSiteAndRecoveryClockSurviveFailure() public {
        (,, bytes32 first) = _send(ALICE);
        assertTrue(_deliver(first, _result(JOB_1)));
        resolver.setContenthash(_cid(1));
        site.confirmVersion(first, _result(JOB_1));

        (uint256 second,, bytes32 failure) = _send(BOB);
        vm.warp(site.round(second).skipAt - 1);
        assertTrue(_fail(failure));
        assertLt(intake.lastGasUsed(), 200_000);
        assertEq(site.version(1).requestId, first);
        vm.expectPartialRevert(IntakeAdapter.TooEarly.selector);
        site.skip(second);
        vm.warp(site.round(second).skipAt);
        site.skip(second);
        assertEq(site.newestJobId(), JOB_1);
        assertEq(site.latestVersionId(), 1);
    }

    function testJobCanAdvanceWithoutReplacingPublishedVersion() public {
        (,, bytes32 first) = _send(ALICE);
        assertTrue(_deliver(first, _result(JOB_1)));
        resolver.setContenthash(_cid(1));
        site.confirmVersion(first, _result(JOB_1));

        (,, bytes32 second) = _send(BOB);
        assertTrue(_deliver(second, _result(JOB_2)));
        uint256 until = uint256(site.buildOf(second).updatedAt) + 1 days;
        vm.warp(until - 1);
        vm.expectRevert(abi.encodeWithSelector(Changeme.PublicationPending.selector, until));
        site.confirmVersion(second, _result(JOB_2));
        vm.warp(until);
        assertEq(site.confirmVersion(second, _result(JOB_2)), 0);
        assertEq(site.latestVersionId(), 1);
        assertEq(site.newestJobId(), JOB_2);
        _send(CAROL);
        assertEq(vm.parseJsonString(string(intake.lastBody()), ".parentJobId"), JOB_2);
    }

    function testBoundedRoundCanBeCancelledWithoutStrandingNextRound() public {
        intake.setPrice(site.ACTION_OPEN(), site.IMD(), 10 ether);
        uint256 cap = site.MAX_WISHES_PER_ROUND();
        for (uint256 i; i < cap; ++i) {
            (uint256 id,) = _fund(ALICE, MIN);
            assertEq(id, 1);
        }
        (uint256 later, uint256 laterToken) = _fund(BOB, PRICE);
        assertEq(later, 2);
        assertEq(site.round(1).tokenIds.length, cap);
        uint256 expiry = site.round(1).openedAt + 1 days;
        vm.warp(expiry - 1);
        vm.expectPartialRevert(IntakeAdapter.TooEarly.selector);
        site.cancelQueued(1);
        vm.warp(expiry);
        intake.setPrice(site.ACTION_OPEN(), site.IMD(), PRICE);
        vm.expectRevert(Changeme.AlreadyFunded.selector);
        site.cancelQueued(1);
        intake.setPrice(site.ACTION_OPEN(), site.IMD(), 0);
        site.cancelQueued(1);
        assertEq(site.queueHead(), later);
        assertEq(site.refundable(laterToken), 0);
        for (uint256 i = 1; i <= cap; ++i) {
            assertEq(site.claimRefund(i), MIN);
        }
        assertEq(imd.balanceOf(ALICE), INITIAL);
        assertEq(site.reservedIMD(), PRICE);
        assertEq(site.totalSupply(), cap + 1);
        intake.setPrice(site.ACTION_OPEN(), site.IMD(), PRICE);
        site.dispatch(later, 0);
        assertEq(imd.balanceOf(address(site)), 0);
    }

    function testFundedQueuedRoundCanExitIfQuotedOrdersFail() public {
        (uint256 active,,) = _send(ALICE);
        (uint256 queued, uint256 tokenId) = _fund(BOB, PRICE);
        intake.setSkipCollect(true);
        uint256 expiry = site.round(queued).openedAt + site.QUEUE_TIMEOUT();
        vm.warp(expiry - 1);
        site.skip(active);
        vm.expectPartialRevert(IntakeAdapter.ResidualAllowance.selector);
        site.dispatch(queued, 0);
        vm.expectRevert(Changeme.AlreadyFunded.selector);
        site.cancelQueued(queued);
        vm.warp(expiry);
        vm.etch(address(intake), hex"60006000fd");
        site.cancelQueued(queued);
        assertEq(site.claimRefund(tokenId), PRICE);
        assertEq(imd.balanceOf(BOB), INITIAL);
    }

    function testMaxLengthBatchCanDispatch() public {
        uint256 cap = site.MAX_WISHES_PER_ROUND();
        uint256 quote = cap * MIN;
        intake.setPrice(site.ACTION_OPEN(), site.IMD(), quote);
        bytes memory wish = new bytes(site.MAX_WISH_LENGTH());
        for (uint256 i; i < wish.length; ++i) {
            wish[i] = "a";
        }
        for (uint256 i; i < cap; ++i) {
            vm.prank(ALICE);
            site.fund(string(wish), MIN);
        }
        assertEq(site.activeRoundId(), 1);
        assertLt(intake.lastBody().length, site.MAX_BODY_BYTES());
        assertEq(imd.balanceOf(TREASURY), quote);
    }

    function testRejectedContributionAndBadIntakeAreAtomic() public {
        vm.prank(ALICE);
        vm.expectPartialRevert(WishReceipt.InvalidWishCharacter.selector);
        site.fund("illegal <markup>", MIN);
        vm.prank(ALICE);
        vm.expectRevert(Changeme.BelowMinimum.selector);
        site.fund("valid", MIN - 1);
        intake.setSkipCollect(true);
        vm.prank(ALICE);
        vm.expectPartialRevert(IntakeAdapter.ResidualAllowance.selector);
        site.sendNow("valid", PRICE);
        assertEq(site.roundCount(), 0);
        assertEq(site.totalSupply(), 0);
        assertEq(site.reservedIMD(), 0);
        assertEq(imd.balanceOf(ALICE), INITIAL);
        assertEq(imd.allowance(address(site), address(intake)), 0);
    }

    function testFuzzExactSingleAndSharedConservation(uint96 rawPrice, uint96 rawDeposit, uint96 rawSecond) public {
        uint256 price = bound(rawPrice, 1, 10 ether);
        intake.setPrice(site.ACTION_OPEN(), site.IMD(), price);
        vm.prank(ALICE);
        (uint256 roundId, uint256 tokenId,) = site.sendNow("tiny or big", 10 ether);
        assertEq(imd.balanceOf(ALICE), INITIAL - price);
        assertEq(site.refundable(tokenId), 0);
        uint256 first = bound(rawDeposit, MIN, 10 ether);
        uint256 second = bound(rawSecond, MIN, 10 ether);
        (uint256 queued, uint256 a) = _fund(BOB, first);
        (, uint256 b) = _fund(CAROL, second);
        vm.warp(site.round(roundId).skipAt);
        site.skip(roundId);

        uint256 shortfall = price > first + second ? price - first - second : 0;
        vm.prank(ALICE);
        site.dispatch(queued, shortfall);
        uint256 owed = first + second + shortfall - price;
        assertEq(site.refundable(a) + site.refundable(b), owed);
        assertEq(site.reservedIMD(), owed);
        assertEq(imd.balanceOf(address(site)), owed);
        assertEq(imd.balanceOf(TREASURY), 2 * price);
        assertEq(imd.balanceOf(ALICE), INITIAL - price - shortfall);
        assertEq(imd.allowance(address(site), address(intake)), 0);
    }
}

contract RoundHandler is Test {
    Changeme private immutable _site;
    MockIMD private immutable _imd;
    MockIntake private immutable _intake;
    uint256 public expectedTreasury;
    uint256 public donations;
    uint256 public acceptedWishes;

    constructor(Changeme site, MockIMD imd, MockIntake intake) {
        _site = site;
        _imd = imd;
        _intake = intake;
        imd.approve(address(site), type(uint256).max);
    }

    function sendNow(uint256 maxPrice) external {
        (, uint256 price) = _site.nextBuildQuote();
        try _site.sendNow("round trip", bound(maxPrice, 0, 2 ether)) {
            ++acceptedWishes;
            expectedTreasury += price;
        } catch {}
    }

    function fund(uint256 amount) external {
        (, uint256 price) = _site.nextBuildQuote();
        bool wasBusy = _site.busy();
        try _site.fund("shape the page", bound(amount, 0.1 ether, 2 ether)) {
            ++acceptedWishes;
            if (!wasBusy && _site.busy()) expectedTreasury += price;
        } catch {}
    }

    function dispatch(uint256 maxShortfall) external {
        (, uint256 price) = _site.nextBuildQuote();
        try _site.dispatch(_site.queueHead(), bound(maxShortfall, 0, 2 ether)) {
            expectedTreasury += price;
        } catch {}
    }

    function retry() external {
        uint256 active = _site.activeRoundId();
        bytes32 requestId = _site.round(active).requestId;
        (, uint256 price) = _site.nextBuildQuote();
        try _site.retry(requestId, 2 ether) {
            expectedTreasury += price;
        } catch {}
    }

    function recover(bool cancel) external {
        if (cancel) {
            try _site.cancelQueued(_site.queueHead()) {} catch {}
        } else {
            try _site.skip(_site.activeRoundId()) {} catch {}
        }
    }

    function refund(uint256 tokenId) external {
        try _site.claimRefund(bound(tokenId, 1, _site.totalSupply() + 1)) {} catch {}
    }

    function advance(uint32 elapsed, uint256 rawPrice) external {
        vm.warp(block.timestamp + bound(elapsed, 0, 2 days));
        (bytes32 action,) = _site.nextBuildQuote();
        _intake.setPrice(action, address(_imd), bound(rawPrice, 0, 2 ether));
    }

    function donate(uint256 amount) external {
        amount = bound(amount, 0, 0.1 ether);
        _imd.transfer(address(_site), amount);
        donations += amount;
    }
}

contract ChangemeInvariant is RoundFixture {
    RoundHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new RoundHandler(site, imd, intake);
        imd.mint(address(handler), INITIAL);
        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = RoundHandler.sendNow.selector;
        selectors[1] = RoundHandler.fund.selector;
        selectors[2] = RoundHandler.dispatch.selector;
        selectors[3] = RoundHandler.retry.selector;
        selectors[4] = RoundHandler.recover.selector;
        selectors[5] = RoundHandler.refund.selector;
        selectors[6] = RoundHandler.advance.selector;
        selectors[7] = RoundHandler.donate.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_conservationAndNoCrossRoundSpend() public view {
        assertEq(site.totalSupply(), handler.acceptedWishes());
        uint256 liabilities;
        for (uint256 roundId = 1; roundId <= site.roundCount(); ++roundId) {
            Changeme.Round memory r = site.round(roundId);
            assertLe(r.tokenIds.length, site.MAX_WISHES_PER_ROUND());
            assertLe(r.depositsSpent, r.deposits);
            assertEq(r.state == Changeme.RoundState.Active, site.activeRoundId() == roundId);
            if (r.state == Changeme.RoundState.Queued) {
                liabilities += r.deposits;
                assertEq(r.depositsSpent, 0);
            }
            for (uint256 i; i < r.tokenIds.length; ++i) {
                uint256 tokenId = r.tokenIds[i];
                assertEq(site.receipt(tokenId).roundId, roundId);
                assertEq(site.ownerOf(tokenId), address(handler));
                liabilities += site.refundable(tokenId);
            }
        }
        uint256 treasury = imd.balanceOf(TREASURY);
        uint256 held = imd.balanceOf(address(site));
        assertEq(site.reservedIMD(), liabilities);
        assertEq(held, liabilities + handler.donations());
        assertEq(treasury, handler.expectedTreasury());
        assertEq(held + treasury + imd.balanceOf(address(handler)), INITIAL);
        assertEq(imd.allowance(address(site), address(intake)), 0);
    }
}
