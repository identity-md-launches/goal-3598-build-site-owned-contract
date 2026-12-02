// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title The parts of the IdentityMD Intake (version 2) that changeme uses
/// @notice Signatures copied from the verified source of the Ethereum mainnet Intake at
/// 0xa43e6F75ee006411F79Ac1C84120606C2330DE82 (contract `Intake`, file src/Intake.sol,
/// solc 0.8.26, optimizer 200 runs, Cancun). See docs/intake.md for the evidence.
interface IIntake {
    /// @dev `target` is called with `selector` when the work ends with a result.
    struct Callback {
        address target;
        bytes4 selector;
    }

    /// @notice Buys `action` with `body` as its request. For an ERC-20 `asset` the Intake pulls
    /// `amount` from the caller with `transferFrom` straight to its `payTo`; it holds nothing.
    /// Reverts `ActionNotSold` when the price is zero and `PriceNotMet` when `amount` is short.
    /// @return requestId keccak256(abi.encode(block.chainid, intake, ++nonce)); the key every
    /// later callback and `Completed` event carries.
    function request(bytes32 action, bytes calldata body, Callback calldata callback, address asset, uint256 amount)
        external
        payable
        returns (bytes32 requestId);

    /// @notice `request`, plus `onFailure` on `callback.target`, called with
    /// `(bytes32 requestId, uint8 status, bytes32 reason, uint16 agreed, uint16 answered, bytes signature)`
    /// when the plane refuses the ask (status 1) or the work ends without a result (status 2).
    function requestWithFailure(
        bytes32 action,
        bytes calldata body,
        Callback calldata callback,
        bytes4 onFailure,
        address asset,
        uint256 amount
    ) external payable returns (bytes32 requestId);

    /// @notice The live price of `action` in `asset`; zero means not sold.
    function priceOf(bytes32 action, address asset) external view returns (uint256);

    /// @notice What the Intake keeps per request.
    function requests(bytes32 requestId)
        external
        view
        returns (address payer, address callbackTarget, bytes4 callbackSelector, bool completed);

    function failureSelectorOf(bytes32 requestId) external view returns (bytes4);

    /// @notice Gas given to a callback (200,000 at the time of writing).
    function callbackGas() external view returns (uint64);

    /// @notice The only caller of `complete`, which is the only function that calls back.
    function writer() external view returns (address);

    function MAX_BODY_BYTES() external view returns (uint256);
}
