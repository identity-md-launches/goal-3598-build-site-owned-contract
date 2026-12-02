// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IIntake} from "./IIntake.sol";
import {WebsiteRequest} from "./WebsiteRequest.sol";

/// @title changeme's door to the IMD swarm
/// @notice Orders website builds from the mainnet Intake in IMD at the live price, takes the
/// Intake's callbacks, and learns the project's newest job from the authenticated result.
/// @dev Inherit once into the single immutable changeme ERC-721. It has no owner, no setter, no
/// fee and no way to move IMD except paying the Intake exactly the live price of one build.
///
/// Life of a build (see docs/intake.md):
/// 1. `_orderBuild(wishes, maxCharge)`: job.open on the first build, job.continue on
///    the newest recorded job afterwards. Status `Pending`.
/// 2. The Intake's writer calls `complete`, which calls `onIntakeResult` (status `Delivered`,
///    result hash stored) or `onIntakeFailure` (status `Failed`) with 200,000 gas.
/// 3. Anyone passes the `result.json` behind the delivered hash to the controller, which calls
///    `_recordBuild`: its keccak256 must equal the hash the Intake delivered, and its `jobId`
///    becomes the parent of the next build. Status `Recorded`.
/// 4. A build still `Pending` or `Delivered` one day after its last change may be given up with
///    `_abandonBuild` (status `Abandoned`), so nothing can freeze the site.
abstract contract IntakeAdapter {
    using SafeERC20 for IERC20;

    /// @notice The IdentityMD Intake on Ethereum mainnet.
    address public constant INTAKE = 0xa43e6F75ee006411F79Ac1C84120606C2330DE82;
    /// @notice The IMD token on Ethereum mainnet, the asset every build is paid in.
    address public constant IMD = 0xD34a99Bc0f67aE1bbd63C660e6d0b0dd03E263B7;
    /// @notice Intake action names: the action, an at sign, the version, right-padded.
    bytes32 public constant ACTION_OPEN = "job.open@job-1";
    bytes32 public constant ACTION_CONTINUE = "job.continue@job-1";
    /// @notice The Intake's own body limit (`Intake.MAX_BODY_BYTES`).
    uint256 public constant MAX_BODY_BYTES = 16_384;
    /// @notice How long a build may sit without progress before anyone may give it up.
    uint256 public constant BUILD_TIMEOUT = 1 days;

    enum BuildStatus {
        None,
        Pending,
        Delivered,
        Failed,
        Recorded,
        Abandoned
    }

    struct Build {
        BuildStatus status;
        bool continuation;
        uint64 orderedAt;
        uint64 updatedAt;
        uint8 failureStatus;
        uint128 charged;
        bytes32 resultHash;
    }

    mapping(bytes32 requestId => Build) private _builds;
    string private _newestJobId;
    string private _projectId;
    bytes32 private _newestJobRequest;

    event BuildOrdered(bytes32 indexed requestId, bytes32 indexed action, string parentJobId, uint256 charged);
    event BuildDelivered(bytes32 indexed requestId, bytes32 resultHash, string uri);
    event BuildFailed(bytes32 indexed requestId, uint8 status, bytes32 reason);
    event BuildRecorded(bytes32 indexed requestId, string jobId);
    event BuildAbandoned(bytes32 indexed requestId, BuildStatus from);

    error ActionNotSold(bytes32 action);
    error PriceAboveLimit(uint256 price, uint256 maxCharge);
    error InsufficientIMD(uint256 price, uint256 balance);
    error BodyTooLong(uint256 length);
    error ChargeMismatch(uint256 expected, uint256 spent);
    error ResidualAllowance(uint256 allowance);
    error DuplicateRequest(bytes32 requestId);
    error NotIntake(address caller);
    error UnexpectedStatus(bytes32 requestId, BuildStatus status);
    error ResultHashMismatch(bytes32 expected, bytes32 actual);
    error ProjectMismatch(string expected, string actual);
    error TooEarly(uint256 at);

    // ---- views ----

    /// @notice A build by its Intake request id.
    function buildOf(bytes32 requestId) public view returns (Build memory) {
        return _builds[requestId];
    }

    /// @notice The job the next build continues; empty before the first build is recorded.
    function newestJobId() public view returns (string memory) {
        return _newestJobId;
    }

    /// @notice The request whose result set `newestJobId`.
    function newestJobRequest() public view returns (bytes32) {
        return _newestJobRequest;
    }

    /// @notice The swarm project every build belongs to; empty before the first record.
    function projectId() public view returns (string memory) {
        return _projectId;
    }

    /// @notice The action the next order will buy and its live price in IMD (zero: not sold).
    function nextBuildQuote() public view returns (bytes32 action, uint256 price) {
        action = bytes(_newestJobId).length == 0 ? ACTION_OPEN : ACTION_CONTINUE;
        price = IIntake(INTAKE).priceOf(action, IMD);
    }

    // ---- for the controller ----

    /// @notice Pays the Intake exactly the live price and orders one build of `wishes`.
    /// @param wishes Validated wishes, 1 to 40, each at most 160 bytes.
    /// @param maxCharge The most the caller accepts to pay; reverts above it.
    /// @return requestId The Intake's id for this build.
    /// @return charged The IMD paid, equal to the live price.
    function _orderBuild(string[] memory wishes, uint256 maxCharge)
        internal
        returns (bytes32 requestId, uint256 charged)
    {
        bool continuation = bytes(_newestJobId).length != 0;
        bytes32 action;
        (action, charged) = nextBuildQuote();
        if (charged == 0) revert ActionNotSold(action);
        if (charged > maxCharge) revert PriceAboveLimit(charged, maxCharge);

        bytes memory body = continuation
            ? WebsiteRequest.continueBody(wishes, _newestJobId)
            : WebsiteRequest.openBody(wishes);
        if (body.length > MAX_BODY_BYTES) revert BodyTooLong(body.length);

        IERC20 imd = IERC20(IMD);
        uint256 before = imd.balanceOf(address(this));
        if (before < charged) revert InsufficientIMD(charged, before);

        imd.forceApprove(INTAKE, charged);
        requestId = IIntake(INTAKE).requestWithFailure(
            action,
            body,
            IIntake.Callback(address(this), this.onIntakeResult.selector),
            this.onIntakeFailure.selector,
            IMD,
            charged
        );
        uint256 left = imd.allowance(address(this), INTAKE);
        if (left != 0) revert ResidualAllowance(left);
        uint256 spent = before - imd.balanceOf(address(this));
        if (spent != charged) revert ChargeMismatch(charged, spent);
        if (_builds[requestId].status != BuildStatus.None) revert DuplicateRequest(requestId);

        _builds[requestId] = Build({
            status: BuildStatus.Pending,
            continuation: continuation,
            orderedAt: uint64(block.timestamp),
            updatedAt: uint64(block.timestamp),
            failureStatus: 0,
            charged: uint128(charged),
            resultHash: bytes32(0)
        });
        emit BuildOrdered(requestId, action, _newestJobId, charged);
    }

    /// @notice Accepts the `result.json` of a delivered build: its keccak256 must equal the result
    /// hash the Intake delivered, it must be complete, belong to this project, and its `jobId`
    /// becomes the parent of the next build. Anyone may supply the bytes; the hash authenticates them.
    function _recordBuild(bytes32 requestId, bytes memory resultJson) internal returns (string memory jobId) {
        Build storage b = _builds[requestId];
        if (b.status != BuildStatus.Delivered) revert UnexpectedStatus(requestId, b.status);
        bytes32 actual = keccak256(resultJson);
        if (actual != b.resultHash) revert ResultHashMismatch(b.resultHash, actual);
        string memory project;
        (jobId, project) = WebsiteRequest.readResult(resultJson);
        if (bytes(_projectId).length == 0) {
            _projectId = project;
        } else if (keccak256(bytes(project)) != keccak256(bytes(_projectId))) {
            revert ProjectMismatch(_projectId, project);
        }
        b.status = BuildStatus.Recorded;
        b.updatedAt = uint64(block.timestamp);
        _newestJobId = jobId;
        _newestJobRequest = requestId;
        emit BuildRecorded(requestId, jobId);
    }

    /// @notice Gives up a build that has been `Pending` or `Delivered` for `BUILD_TIMEOUT`.
    /// A later callback for it is refused; the newest job stays the last recorded one.
    function _abandonBuild(bytes32 requestId) internal {
        Build storage b = _builds[requestId];
        BuildStatus from = b.status;
        if (from != BuildStatus.Pending && from != BuildStatus.Delivered) revert UnexpectedStatus(requestId, from);
        uint256 at = uint256(b.updatedAt) + BUILD_TIMEOUT;
        if (block.timestamp < at) revert TooEarly(at);
        b.status = BuildStatus.Abandoned;
        b.updatedAt = uint64(block.timestamp);
        emit BuildAbandoned(requestId, from);
    }

    /// @dev Called inside the 200,000-gas result callback after the build is marked `Delivered`.
    /// Keep it to a few storage writes (well under 100,000 gas); a revert here undoes the delivery.
    function _onBuildDelivered(bytes32 requestId, bytes32 resultHash) internal virtual {}

    /// @dev Called inside the 200,000-gas failure callback after the build is marked `Failed`.
    function _onBuildFailed(bytes32 requestId, uint8 status) internal virtual {}

    // ---- Intake callbacks ----

    /// @notice Result callback, `(bytes32 requestId, bytes32 resultHash, string uri)`. Only the
    /// Intake may call it, once, for a pending build of this contract.
    function onIntakeResult(bytes32 requestId, bytes32 resultHash, string calldata uri) external {
        if (msg.sender != INTAKE) revert NotIntake(msg.sender);
        Build storage b = _builds[requestId];
        if (b.status != BuildStatus.Pending) revert UnexpectedStatus(requestId, b.status);
        b.updatedAt = uint64(block.timestamp);
        if (resultHash == bytes32(0)) {
            // A result without a document cannot name the next parent: treat it as a failure.
            b.status = BuildStatus.Failed;
            b.failureStatus = 2;
            emit BuildFailed(requestId, 2, bytes32(0));
            _onBuildFailed(requestId, 2);
            return;
        }
        b.status = BuildStatus.Delivered;
        b.resultHash = resultHash;
        emit BuildDelivered(requestId, resultHash, uri);
        _onBuildDelivered(requestId, resultHash);
    }

    /// @notice Failure callback, `(bytes32 requestId, uint8 status, bytes32 reason, uint16 agreed,
    /// uint16 answered, bytes signature)`: status 1 refused, 2 ended without a result.
    function onIntakeFailure(bytes32 requestId, uint8 status, bytes32 reason, uint16, uint16, bytes calldata)
        external
    {
        if (msg.sender != INTAKE) revert NotIntake(msg.sender);
        Build storage b = _builds[requestId];
        if (b.status != BuildStatus.Pending) revert UnexpectedStatus(requestId, b.status);
        b.status = BuildStatus.Failed;
        b.failureStatus = status;
        b.updatedAt = uint64(block.timestamp);
        emit BuildFailed(requestId, status, reason);
        _onBuildFailed(requestId, status);
    }
}
