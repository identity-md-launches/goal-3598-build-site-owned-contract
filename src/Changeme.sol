// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {WishReceipt} from "./receipt/WishReceipt.sol";
import {IntakeAdapter} from "./intake/IntakeAdapter.sol";

/// @notice One project, with transferable receipts for the wishes that fund it.
contract Changeme is WishReceipt, IntakeAdapter {
    using SafeERC20 for IERC20;

    uint256 public constant MIN_CONTRIBUTION = 0.1 ether;
    uint256 public constant MAX_WISHES_PER_ROUND = 40;
    uint256 public constant QUEUE_TIMEOUT = 7 days;
    address public constant ENS = 0x00000000000C2E074eC69A0dFb2997BA6C7d2e1e;
    bytes32 public constant SITE_NODE = 0xc6b13660620ed6a877c2494c7be2cdfdd507666f344d3c004656e51cb7fe5fc8;

    enum RoundState {
        None,
        Queued,
        Active,
        Finished,
        Skipped,
        Cancelled
    }

    enum AttemptState {
        None,
        Active,
        Superseded,
        Skipped,
        Confirmed
    }

    struct Round {
        RoundState state;
        uint256 openedAt;
        uint256 skipAt;
        uint256 deposits;
        uint256 depositsSpent;
        bytes32 requestId;
        uint256 nextQueued;
        uint256[] tokenIds;
    }

    struct Attempt {
        AttemptState state;
        uint256 roundId;
        bytes32 previousContent;
    }

    struct Deposit {
        uint256 amount;
        uint256 start;
        bool claimed;
    }

    struct Version {
        uint256 roundId;
        bytes32 requestId;
        bytes contenthash;
    }

    error Busy();
    error WrongRound(uint256 roundId);
    error WrongAttempt(bytes32 requestId);
    error BelowMinimum();
    error ShortfallAboveLimit(uint256 shortfall, uint256 limit);
    error UnsupportedPrice(uint256 price);
    error NoRefund();
    error PublicationPending(uint256 until);
    error OpenProjectMismatch();
    error JobAlreadyRecorded(bytes32 jobKey);
    error AlreadyFunded();
    error PaymentMismatch();
    error ReentrantCall();

    event Contribution(uint256 indexed roundId, uint256 indexed tokenId, address indexed contributor, uint256 amount);
    event AttemptStarted(uint256 indexed roundId, bytes32 indexed requestId, address indexed sponsor, uint256 topUp);
    event AttemptClosed(uint256 indexed roundId, bytes32 indexed requestId, AttemptState state);
    event QueueCancelled(uint256 indexed roundId);
    event Refunded(uint256 indexed tokenId, address indexed contributor, uint256 amount);
    event VersionPublished(
        uint256 indexed versionId, uint256 indexed roundId, bytes32 indexed requestId, bytes contenthash
    );

    uint256 public roundCount;
    uint256 public queueHead;
    uint256 public queueTail;
    uint256 public activeRoundId;
    uint256 public latestVersionId;

    /// @notice IMD still owed to queued rounds or available to claim as a refund.
    uint256 public reservedIMD;

    mapping(uint256 => Round) private _rounds;
    mapping(uint256 => Deposit) private _deposits;
    mapping(bytes32 => Attempt) public attempts;
    mapping(uint256 => Version) private _versions;
    mapping(bytes32 => bool) private _recordedJobs;
    bool private _locked;

    modifier guarded() {
        if (_locked) revert ReentrantCall();
        _locked = true;
        _;
        _locked = false;
    }

    function busy() external view returns (bool) {
        return activeRoundId != 0;
    }

    function round(uint256 roundId) external view returns (Round memory) {
        return _rounds[roundId];
    }

    function version(uint256 versionId) external view returns (Version memory) {
        return _versions[versionId];
    }

    /// @notice Buy a single-wish build while idle, paying at most maxPrice.
    function sendNow(string calldata wish, uint256 maxPrice)
        external
        guarded
        returns (uint256 roundId, uint256 tokenId, bytes32 requestId)
    {
        _requireIdle();
        uint256 price = _price();
        if (price > maxPrice) revert PriceAboveLimit(price, maxPrice);
        roundId = _newRound();
        tokenId = _contribute(roundId, wish, price);
        requestId = _dispatch(roundId, price, 0);
    }

    /// @notice Add one wish to the shared queue for an exact amount of IMD.
    /// @dev If idle and ready, dispatches the head (which may be an older round).
    function fund(string calldata wish, uint256 amount) external guarded returns (uint256 roundId, uint256 tokenId) {
        if (amount < MIN_CONTRIBUTION) revert BelowMinimum();
        roundId = queueTail;
        if (roundId == 0 || _rounds[roundId].tokenIds.length == MAX_WISHES_PER_ROUND) {
            roundId = _newRound();
            if (queueTail == 0) queueHead = roundId;
            else _rounds[queueTail].nextQueued = roundId;
            queueTail = roundId;
        }
        tokenId = _contribute(roundId, wish, amount);

        if (activeRoundId == 0) {
            (, uint256 price) = nextBuildQuote();
            if (price != 0 && price <= type(uint128).max && _rounds[queueHead].deposits >= price) {
                _dispatch(queueHead, price, 0);
            }
        }
    }

    /// @notice Order the queue head while idle. Optionally sponsor exactly its shortfall.
    /// @dev A sponsor purchases the missing part of the job without adding a wish or receipt.
    function dispatch(uint256 roundId, uint256 maxShortfall) external guarded returns (bytes32 requestId) {
        _requireIdle();
        _requireHead(roundId);
        uint256 price = _price();
        uint256 deposited = _rounds[roundId].deposits;
        uint256 shortfall = price > deposited ? price - deposited : 0;
        if (shortfall > maxShortfall) revert ShortfallAboveLimit(shortfall, maxShortfall);
        return _dispatch(roundId, price, shortfall);
    }

    /// @notice Release the queue head after a day if underfunded, or after seven days regardless.
    function cancelQueued(uint256 roundId) external guarded {
        _requireHead(roundId);
        Round storage r = _rounds[roundId];
        _requireTime(r.openedAt + BUILD_TIMEOUT);
        // Recovery remains available even when Intake quotes a price but cannot take an order.
        if (block.timestamp < r.openedAt + QUEUE_TIMEOUT) {
            (, uint256 price) = nextBuildQuote();
            if (price != 0 && price <= type(uint128).max && r.deposits >= price) revert AlreadyFunded();
        }
        _popHead();
        r.state = RoundState.Cancelled;
        emit QueueCancelled(roundId);
    }

    /// @notice Unspent IMD belongs to the original contributor, in deposit order.
    function refundable(uint256 tokenId) public view returns (uint256) {
        Receipt memory original = receipt(tokenId);
        Round storage r = _rounds[original.roundId];
        Deposit storage d = _deposits[tokenId];
        if (d.claimed || r.state == RoundState.Queued) return 0;
        uint256 spent = r.depositsSpent;
        if (spent <= d.start) return d.amount;
        uint256 applied = spent - d.start;
        return applied >= d.amount ? 0 : d.amount - applied;
    }

    /// @notice Anyone may release a refund to the original contributor.
    function claimRefund(uint256 tokenId) external guarded returns (uint256 amount) {
        amount = refundable(tokenId);
        if (amount == 0) revert NoRefund();
        address contributor = receipt(tokenId).contributor;
        _deposits[tokenId].claimed = true;
        reservedIMD -= amount;
        IERC20(IMD).safeTransfer(contributor, amount);
        emit Refunded(tokenId, contributor, amount);
    }

    /// @notice Pay for another attempt at these same wishes after the current attempt is a day old.
    function retry(bytes32 requestId, uint256 maxPrice) external guarded returns (bytes32 replacement) {
        uint256 roundId = activeRoundId;
        Round storage r = _rounds[roundId];
        if (roundId == 0 || r.requestId != requestId) revert WrongAttempt(requestId);
        _requireTime(uint256(buildOf(requestId).orderedAt) + BUILD_TIMEOUT);
        uint256 price = _price();
        if (price > maxPrice) revert PriceAboveLimit(price, maxPrice);
        _close(requestId, AttemptState.Superseded);
        _pull(price);
        return _start(roundId, price, price);
    }

    /// @notice Release this round a day after its first order, even if someone has retried it.
    function skip(uint256 roundId) external guarded {
        if (roundId == 0 || activeRoundId != roundId) revert WrongRound(roundId);
        Round storage r = _rounds[roundId];
        _requireTime(r.skipAt);
        _close(r.requestId, AttemptState.Skipped);
        r.state = RoundState.Skipped;
        activeRoundId = 0;
    }

    /// @notice Confirm the active result using the exact document authenticated by Intake.
    /// @return versionId Zero when the job was recorded without a fresh IPFS contenthash.
    function confirmVersion(bytes32 requestId, bytes calldata resultJson) external guarded returns (uint256 versionId) {
        uint256 roundId = activeRoundId;
        Round storage r = _rounds[roundId];
        if (roundId == 0 || r.requestId != requestId) revert WrongAttempt(requestId);
        Build memory build = buildOf(requestId);
        if (build.status != BuildStatus.Delivered) revert UnexpectedStatus(requestId, build.status);
        bytes memory contenthash = _siteContenthash();
        bool fresh = contenthash.length != 0 && keccak256(contenthash) != attempts[requestId].previousContent;
        uint256 publicationDeadline = uint256(build.updatedAt) + BUILD_TIMEOUT;
        if (!fresh && block.timestamp < publicationDeadline) revert PublicationPending(publicationDeadline);

        bytes32 jobKey = keccak256(bytes(_recordBuild(requestId, resultJson)));
        if (!build.continuation && jobKey != keccak256(bytes(projectId()))) revert OpenProjectMismatch();
        if (_recordedJobs[jobKey]) revert JobAlreadyRecorded(jobKey);
        _recordedJobs[jobKey] = true;
        _close(requestId, AttemptState.Confirmed);
        r.state = RoundState.Finished;
        activeRoundId = 0;

        if (fresh) {
            versionId = ++latestVersionId;
            _versions[versionId] = Version(roundId, requestId, contenthash);
            emit VersionPublished(versionId, roundId, requestId, contenthash);
        }
    }

    function _newRound() private returns (uint256 id) {
        id = ++roundCount;
        Round storage r = _rounds[id];
        r.state = RoundState.Queued;
        r.openedAt = block.timestamp;
    }

    function _contribute(uint256 roundId, string calldata wish, uint256 amount) private returns (uint256 tokenId) {
        tokenId = _mintWishReceipt(msg.sender, roundId, wish);
        Round storage r = _rounds[roundId];
        _deposits[tokenId] = Deposit(amount, r.deposits, false);
        r.deposits += amount;
        r.tokenIds.push(tokenId);
        reservedIMD += amount;
        _pull(amount);
        emit Contribution(roundId, tokenId, msg.sender, amount);
    }

    function _dispatch(uint256 roundId, uint256 price, uint256 shortfall) private returns (bytes32) {
        if (roundId == queueHead) _popHead();
        Round storage r = _rounds[roundId];
        r.state = RoundState.Active;
        r.skipAt = block.timestamp + BUILD_TIMEOUT;
        r.depositsSpent = price - shortfall;
        reservedIMD -= r.depositsSpent;
        activeRoundId = roundId;
        if (shortfall != 0) _pull(shortfall);
        return _start(roundId, price, shortfall);
    }

    function _start(uint256 roundId, uint256 price, uint256 topUp) private returns (bytes32 requestId) {
        Round storage r = _rounds[roundId];
        uint256 count = r.tokenIds.length;
        string[] memory wishes = new string[](count);
        for (uint256 i; i < count; ++i) {
            wishes[i] = receipt(r.tokenIds[i]).wish;
        }
        bytes32 previousContent = keccak256(_siteContenthash());
        uint256 charged;
        (requestId, charged) = _orderBuild(wishes, price);
        if (charged != price) revert PaymentMismatch();
        r.requestId = requestId;
        attempts[requestId] = Attempt(AttemptState.Active, roundId, previousContent);
        emit AttemptStarted(roundId, requestId, msg.sender, topUp);
    }

    function _pull(uint256 amount) private {
        IERC20 imd = IERC20(IMD);
        uint256 before = imd.balanceOf(address(this));
        imd.safeTransferFrom(msg.sender, address(this), amount);
        if (imd.balanceOf(address(this)) != before + amount) revert PaymentMismatch();
    }

    function _close(bytes32 requestId, AttemptState state) private {
        Attempt storage attempt = attempts[requestId];
        attempt.state = state;
        emit AttemptClosed(attempt.roundId, requestId, state);
    }

    function _popHead() private {
        queueHead = _rounds[queueHead].nextQueued;
        if (queueHead == 0) queueTail = 0;
    }

    function _requireIdle() private view {
        if (activeRoundId != 0) revert Busy();
    }

    function _requireHead(uint256 roundId) private view {
        if (roundId == 0 || roundId != queueHead) revert WrongRound(roundId);
    }

    function _requireTime(uint256 at) private view {
        if (block.timestamp < at) revert TooEarly(at);
    }

    function _price() private view returns (uint256 price) {
        bytes32 action;
        (action, price) = nextBuildQuote();
        if (price == 0) revert ActionNotSold(action);
        if (price > type(uint128).max) revert UnsupportedPrice(price);
    }

    /// @dev Best-effort ERC-1577 snapshot. Bound both external gas and copied returndata.
    function _siteContenthash() private view returns (bytes memory result) {
        bytes32 node = SITE_NODE;
        bytes memory lookup = abi.encodeWithSignature("resolver(bytes32)", node);
        result = new bytes(0);
        address resolver = address(0);
        address registry = ENS;
        assembly ("memory-safe") {
            let ok := staticcall(30000, registry, add(lookup, 32), mload(lookup), 0, 32)
            if and(ok, eq(returndatasize(), 32)) {
                resolver := and(mload(0), 0xffffffffffffffffffffffffffffffffffffffff)
            }
        }
        if (resolver == address(0)) return result;

        lookup = abi.encodeWithSignature("contenthash(bytes32)", node);
        bytes memory reply = new bytes(192);
        uint256 size = 0;
        assembly ("memory-safe") {
            if staticcall(50000, resolver, add(lookup, 32), mload(lookup), add(reply, 32), 192) {
                size := returndatasize()
            }
        }
        if (size < 96 || size > 192) return result;
        uint256 offset;
        uint256 length;
        assembly ("memory-safe") {
            offset := mload(add(reply, 32))
            length := mload(add(reply, 64))
        }
        if (offset != 32 || length != 38 || size != 128) return result;
        // ERC-1577 IPFS, CIDv1 dag-pb or raw, SHA-256 digest.
        if (
            reply[64] != 0xe3 || reply[65] != 0x01 || reply[66] != 0x01 || (reply[67] != 0x70 && reply[67] != 0x55)
                || reply[68] != 0x12 || reply[69] != 0x20
        ) return result;
        result = new bytes(length);
        assembly ("memory-safe") {
            mcopy(add(result, 32), add(reply, 96), length)
        }
    }
}
