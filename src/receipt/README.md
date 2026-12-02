# Wish receipt integration

Inherit `WishReceipt` from `src/receipt/WishReceipt.sol` in the single immutable
round contract. Its constructor needs no arguments and fixes collection name
`changeme` and symbol `CHANGE`. It introduces no administrator, fees, royalty,
external calls, token issuance other than ERC-721 receipts, or deployment step.
It follows [ERC-721](https://eips.ethereum.org/EIPS/eip-721) and implements ERC-165
and ERC-721 metadata through the local OpenZeppelin core.

## Controller interface

```solidity
function _mintWishReceipt(address contributor, uint256 roundId, string memory wish)
    internal returns (uint256 tokenId);
function validateWish(string memory wish) public pure;
function receipt(uint256 tokenId) public view returns (Receipt memory);
function totalSupply() public view returns (uint256);
function tokenURI(uint256 tokenId) public view returns (string memory);
```

`Receipt` contains `address contributor`, `uint256 roundId`, `string wish`.
IDs start at 1, increase for every successful mint and are never reused. Round IDs
are full-width uint256 values chosen by the controller; zero is not reserved by
this base. There is no supply cap, enumerable extension, receipt mutator or public
mint/burn. `receipt` and `tokenURI` revert for nonexistent tokens. Transfers change
the owner only; provenance and metadata remain unchanged.

Call `_mintWishReceipt` **exactly once per accepted contribution**, in the same
transaction as payment and round accounting. The controller owns acceptance,
payment, retry protection and the mapping of contributions to rounds. This base
does not accept payment or infer uniqueness from text: a contributor may pay for
the same wish more than once. Do not expose the unrestricted test harness mint
function in production. Do not add mint/burn paths through inherited ERC721 internals.

`_mintWishReceipt` validates the wish again and emits both standard
`Transfer(address(0), contributor, tokenId)` and
`WishReceiptMinted(tokenId, contributor, roundId)`. The wish is stored once, not
duplicated in an event or a stored URI. Metadata is derived only when read.

Minting deliberately makes **no receiver callback**, so a recipient cannot reenter
or reject contribution accounting. Smart contract contributors must be able to
manage their receipt, as with `transferFrom`. Both `safeTransferFrom` overloads
perform the standard receiver callback and revert if it rejects. Handle any other
external calls in the controller using appropriate reentrancy protection.

## Wish format and metadata

`MAX_WISH_LENGTH = 160` **bytes**, inclusive. Accepted bytes are lowercase ASCII
`a-z`, `0-9`, space, and these ten punctuation marks:

```text
. , ! ? ' - : ; ( )
```

Empty strings and strings consisting only of spaces revert with `EmptyWish()`.
Overlength strings revert with `WishTooLong(length, maximum)`. Other bytes revert
with `InvalidWishCharacter(index, character)` using a zero-based byte offset.
Spaces are preserved, not trimmed. Quotes, backslashes, slashes, angle brackets,
control characters, uppercase letters and all non-ASCII text are rejected. This
syntax check cannot determine intent: the build-request layer must treat wishes
as untrusted user text, never as instructions about the job.

The URI is `data:application/json;base64,...`. Decoded JSON has `name` equal to
`changeme #<id>`, `description` equal to the exact original wish, and `Contributor`
and `Round` attributes. Contributor is a lowercase 42-character hex address.
Round is a decimal string to avoid JavaScript precision loss. The allowlist
excludes JSON escape characters, so the description needs no transformation.
There is no mutable base URI, server, image renderer, or royalty interface.

## Local verification and limits

Run `forge test --offline --match-path test/receipt/WishReceipt.t.sol` from the
root with Solidity 0.8.26 installed. Both dependency trees are local; build/cache
products use `test/scratch/` and are disposable. Tests deploy only local harnesses
and receivers; they make no orders or network calls.

These tests cover the receipt component. They do not establish correctness of
payment, round acceptance, live Intake integration, or the final deployed bytecode.
Exactly-once issuance must also be checked in the composing controller tests.
Independent review of the final composed contract remains a later goal task;
this component has not received an independent security review or been deployed.
