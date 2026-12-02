// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {Base64} from "@openzeppelin/contracts/utils/Base64.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";

/// @title changeme contribution receipts
/// @notice A transferable receipt permanently records its original contributor, round and wish.
/// @dev Inherit into the round controller; this base exposes no external mint or burn operation.
abstract contract WishReceipt is ERC721 {
    using Strings for uint256;

    /// @notice Wishes contain 1-160 ASCII bytes, including at least one non-space byte.
    uint256 public constant MAX_WISH_LENGTH = 160;

    // One bit per allowed byte. This constant avoids a chain of comparisons on every
    // character, particularly for punctuation, without storing a validation table.
    uint256 private constant _ALLOWED_WISH_BYTES = (uint256(0x3ffffff) << 0x61) // a-z
        | (uint256(0x3ff) << 0x30) // 0-9
        | (uint256(1) << 0x20) // space
        | (uint256(1) << 0x2e) | (uint256(1) << 0x2c) // . ,
        | (uint256(1) << 0x21) | (uint256(1) << 0x3f) // ! ?
        | (uint256(1) << 0x27) | (uint256(1) << 0x2d) // ' -
        | (uint256(1) << 0x3a) | (uint256(1) << 0x3b) // : ;
        | (uint256(1) << 0x28) | (uint256(1) << 0x29); // ( )

    struct Receipt {
        address contributor;
        uint256 roundId;
        string wish;
    }

    error EmptyWish();
    error WishTooLong(uint256 length, uint256 maximum);
    error InvalidWishCharacter(uint256 index, bytes1 character);

    /// @notice Standard Transfer also records issuance; this event links a receipt to its round.
    event WishReceiptMinted(uint256 indexed tokenId, address indexed contributor, uint256 indexed roundId);

    uint256 private _totalMinted;
    mapping(uint256 tokenId => Receipt) private _receipts;

    constructor() ERC721("changeme", "CHANGE") {}

    /// @notice Number of issued receipts. IDs start at 1; there is no configured supply cap.
    /// @dev The composing controller must not add a burn path or mint outside _mintWishReceipt.
    function totalSupply() public view returns (uint256) {
        return _totalMinted;
    }

    /// @notice Original provenance, unaffected by transfers or approvals.
    /// @dev Reverts for nonexistent IDs, including zero.
    function receipt(uint256 tokenId) public view returns (Receipt memory) {
        _requireOwned(tokenId);
        return _receipts[tokenId];
    }

    /// @notice Reverts unless wish uses lowercase a-z, digits, spaces or . , ! ? ' - : ; ( ).
    /// @dev Double quotes, backslashes, controls, markup and non-ASCII bytes are excluded.
    ///      This validates syntax only; it cannot establish the meaning or intent of a wish.
    function validateWish(string memory wish) public pure {
        bytes memory text = bytes(wish);
        uint256 length = text.length;
        if (length == 0) revert EmptyWish();
        if (length > MAX_WISH_LENGTH) revert WishTooLong(length, MAX_WISH_LENGTH);

        bool hasNonSpace = false;
        for (uint256 i; i < length; ++i) {
            bytes1 c = text[i];
            if ((_ALLOWED_WISH_BYTES & (uint256(1) << uint8(c))) == 0) {
                // Fail at the first invalid byte; the loop is bounded to 160 iterations.
                // forge-lint: disable-next-line(require-revert-in-loop)
                revert InvalidWishCharacter(i, c);
            }
            if (c != 0x20) hasNonSpace = true;
        }
        if (!hasNonSpace) revert EmptyWish();
    }

    /// @notice Issues one receipt to the original contributor for an accepted contribution.
    /// @dev Call exactly once on the controller's successful contribution path, atomically with
    ///      payment/accounting. Repeated wishes are valid separate contributions, not deduplicated.
    ///      Uses _mint deliberately: no recipient callback can reenter contribution accounting or
    ///      veto a paid contribution. Contract contributors must be able to manage ERC-721 tokens.
    ///      Safe transfers still enforce IERC721Receiver. Reverts roll back both ID and provenance.
    function _mintWishReceipt(address contributor, uint256 roundId, string memory wish)
        internal
        returns (uint256 tokenId)
    {
        validateWish(wish);
        tokenId = ++_totalMinted;
        _receipts[tokenId] = Receipt({contributor: contributor, roundId: roundId, wish: wish});
        // Deliberately avoid recipient callbacks during contribution acceptance; see NatSpec.
        // forge-lint: disable-next-line(unsafe-oz-erc721-mint)
        _mint(contributor, tokenId);
        emit WishReceiptMinted(tokenId, contributor, roundId);
    }

    /// @notice Permanent, self-contained JSON metadata; description is the original plain-text wish.
    /// @dev The allowlist makes wish safe to embed in JSON without escaping. Round is a decimal
    ///      string to preserve full uint256 precision in clients. No external metadata dependency.
    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        _requireOwned(tokenId);
        Receipt storage original = _receipts[tokenId];
        string memory json = string.concat(
            '{"name":"changeme #',
            tokenId.toString(),
            '","description":"',
            original.wish,
            '","attributes":[{"trait_type":"Contributor","value":"',
            Strings.toHexString(original.contributor),
            '"},{"trait_type":"Round","value":"',
            original.roundId.toString(),
            '"}]}'
        );
        return string.concat("data:application/json;base64,", Base64.encode(bytes(json)));
    }
}
