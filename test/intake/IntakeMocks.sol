// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IIntake} from "../../src/intake/IIntake.sol";
import {IntakeAdapter} from "../../src/intake/IntakeAdapter.sol";
import {WebsiteRequest} from "../../src/intake/WebsiteRequest.sol";

/// @dev Minimal IMD stand-in, etched at the mainnet IMD address. Can be told to fail transfers
/// (returning false, which SafeERC20 turns into a revert).
contract MockIMD {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    bool public failTransfers;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function setFailTransfers(bool v) external {
        failTransfers = v;
    }

    function approve(address spender, uint256 value) external returns (bool) {
        allowance[msg.sender][spender] = value;
        emit Approval(msg.sender, spender, value);
        return true;
    }

    function transfer(address to, uint256 value) external returns (bool) {
        if (failTransfers) return false;
        _move(msg.sender, to, value);
        return true;
    }

    function transferFrom(address from, address to, uint256 value) external returns (bool) {
        if (failTransfers) return false;
        uint256 a = allowance[from][msg.sender];
        require(a >= value, "allowance");
        if (a != type(uint256).max) allowance[from][msg.sender] = a - value;
        _move(from, to, value);
        return true;
    }

    function _move(address from, address to, uint256 value) private {
        require(balanceOf[from] >= value, "balance");
        balanceOf[from] -= value;
        balanceOf[to] += value;
        emit Transfer(from, to, value);
    }
}

/// @dev Offline copy of the verified Intake's request/complete logic (src/Intake.sol, version 2),
/// etched at the mainnet Intake address. No owner checks; `complete` is open to `writer`.
contract MockIntake {
    using SafeERC20 for IERC20;

    struct Request {
        address payer;
        address callbackTarget;
        bytes4 callbackSelector;
        bool completed;
    }

    uint256 public constant MAX_BODY_BYTES = 16_384;
    uint256 internal constant CALLBACK_RESERVE = 20_000;
    uint64 public constant callbackGas = 200_000;

    error ActionNotSold(bytes32 action, address asset);
    error PriceNotMet(uint256 price, uint256 amount);
    error EmptyBody();
    error BodyTooLong(uint256 length);
    error UnknownRequest(bytes32 requestId);
    error AlreadyCompleted(bytes32 requestId);
    error FailureArgsMismatch(bytes32 requestId, uint8 status);

    event Requested(
        bytes32 indexed requestId,
        address indexed payer,
        bytes32 indexed action,
        bytes body,
        address callbackTarget,
        bytes4 callbackSelector,
        address asset,
        uint256 amount
    );
    event Completed(bytes32 indexed requestId, uint8 status, bytes32 resultHash, string uri, bool delivered);

    address public payTo;
    bool public skipCollect; // misbehaviour switch: take the order without pulling the payment
    uint256 public nonce;
    mapping(bytes32 => mapping(address => uint256)) public priceOf;
    mapping(bytes32 => Request) public requests;
    mapping(bytes32 => bytes4) public failureSelectorOf;
    bytes public lastBody;
    bytes32 public lastAction;
    uint256 public lastGasUsed;

    function setPrice(bytes32 action, address asset, uint256 amount) external {
        priceOf[action][asset] = amount;
    }

    function setPayTo(address to) external {
        payTo = to;
    }

    function setSkipCollect(bool v) external {
        skipCollect = v;
    }

    function requestWithFailure(
        bytes32 action,
        bytes calldata body,
        IIntake.Callback calldata callback,
        bytes4 onFailure,
        address asset,
        uint256 amount
    ) external payable returns (bytes32 requestId) {
        uint256 price = priceOf[action][asset];
        if (price == 0) revert ActionNotSold(action, asset);
        if (amount < price) revert PriceNotMet(price, amount);
        if (body.length == 0) revert EmptyBody();
        if (body.length > MAX_BODY_BYTES) revert BodyTooLong(body.length);
        requestId = keccak256(abi.encode(block.chainid, address(this), ++nonce));
        requests[requestId] = Request(msg.sender, callback.target, callback.selector, false);
        if (onFailure != bytes4(0)) failureSelectorOf[requestId] = onFailure;
        if (!skipCollect) IERC20(asset).safeTransferFrom(msg.sender, payTo, amount);
        lastBody = body;
        lastAction = action;
        emit Requested(requestId, msg.sender, action, body, callback.target, callback.selector, asset, amount);
    }

    function complete(bytes32 requestId, uint8 status, bytes32 resultHash, string calldata uri, bytes calldata args)
        external
        returns (bool delivered)
    {
        Request storage stored = requests[requestId];
        if (stored.payer == address(0)) revert UnknownRequest(requestId);
        if (stored.completed) revert AlreadyCompleted(requestId);
        stored.completed = true;
        bytes4 selector = stored.callbackSelector;
        if (status != 0) {
            selector = failureSelectorOf[requestId];
            if (selector != bytes4(0) && args.length != 0) {
                if (args.length < 64 || bytes32(args[0:32]) != requestId || uint256(bytes32(args[32:64])) != status) {
                    revert FailureArgsMismatch(requestId, status);
                }
            } else {
                selector = bytes4(0);
            }
        }
        if ((status == 0 || selector != bytes4(0)) && stored.callbackTarget != address(0)) {
            uint256 stipend = callbackGas;
            bytes memory data = bytes.concat(selector, args);
            address target = stored.callbackTarget;
            if (target.code.length > 0) {
                uint256 g = gasleft();
                assembly ("memory-safe") {
                    delivered := call(stipend, target, 0, add(data, 0x20), mload(data), 0, 0)
                }
                lastGasUsed = g - gasleft();
            }
        }
        emit Completed(requestId, status, resultHash, uri, delivered);
    }
}

/// @dev Exposes the adapter's internal interface the way the round controller would.
contract AdapterHarness is IntakeAdapter {
    uint256 public deliveredHooks;
    uint256 public failedHooks;

    function order(string[] memory wishes, uint256 maxCharge) external returns (bytes32, uint256) {
        return _orderBuild(wishes, maxCharge);
    }

    function record(bytes32 requestId, bytes calldata json) external returns (string memory) {
        return _recordBuild(requestId, json);
    }

    function abandon(bytes32 requestId) external {
        _abandonBuild(requestId);
    }

    function _onBuildDelivered(bytes32, bytes32) internal override {
        ++deliveredHooks;
    }

    function _onBuildFailed(bytes32, uint8) internal override {
        ++failedHooks;
    }
}

/// @dev Calls the encoder library's internal functions from a test.
contract WebsiteRequestHarness {
    function openBody(string[] memory w) external pure returns (bytes memory) {
        return WebsiteRequest.openBody(w);
    }

    function continueBody(string[] memory w, string memory parent) external pure returns (bytes memory) {
        return WebsiteRequest.continueBody(w, parent);
    }

    function escapeWish(bytes memory w) external pure returns (bytes memory) {
        return WebsiteRequest.escapeWish(w);
    }

    function readResult(bytes memory json) external pure returns (string memory, string memory) {
        return WebsiteRequest.readResult(json);
    }
}
