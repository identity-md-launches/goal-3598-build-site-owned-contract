// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {WishReceipt} from "../../src/receipt/WishReceipt.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {IERC721Metadata} from "@openzeppelin/contracts/token/ERC721/extensions/IERC721Metadata.sol";
import {IERC721Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";

/// @dev Unrestricted entry point is for tests only. The production controller enforces payment.
contract WishReceiptHarness is WishReceipt {
    function mint(address contributor, uint256 roundId, string memory wish) external returns (uint256) {
        return _mintWishReceipt(contributor, roundId, wish);
    }
}

contract AcceptingWishReceiver is IERC721Receiver {
    address public token;
    address public operator;
    address public from;
    uint256 public tokenId;
    bytes public data;
    address public ownerDuringCallback;
    string public wishDuringCallback;
    uint256 public calls;

    function onERC721Received(address operator_, address from_, uint256 tokenId_, bytes calldata data_)
        external
        returns (bytes4)
    {
        token = msg.sender;
        operator = operator_;
        from = from_;
        tokenId = tokenId_;
        data = data_;
        ownerDuringCallback = IERC721(msg.sender).ownerOf(tokenId_);
        wishDuringCallback = WishReceipt(msg.sender).receipt(tokenId_).wish;
        ++calls;
        return IERC721Receiver.onERC721Received.selector;
    }
}

contract NoWishReceiver {}

contract WrongWishReceiver is IERC721Receiver {
    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return bytes4(0);
    }
}

contract RevertingWishReceiver is IERC721Receiver {
    error Refused(uint256 tokenId);

    function onERC721Received(address, address, uint256 tokenId, bytes calldata) external pure returns (bytes4) {
        revert Refused(tokenId);
    }
}

contract EmptyRevertingWishReceiver is IERC721Receiver {
    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        revert();
    }
}

/// @dev A receiver may transfer the token during the callback, as allowed by ERC-721.
contract ForwardingWishReceiver is IERC721Receiver {
    address private immutable _destination;

    constructor(address destination) {
        _destination = destination;
    }

    function onERC721Received(address, address, uint256 tokenId, bytes calldata) external returns (bytes4) {
        IERC721(msg.sender).transferFrom(address(this), _destination, tokenId);
        return IERC721Receiver.onERC721Received.selector;
    }
}

contract WishReceiptTest is Test {
    WishReceiptHarness private nft;
    address private constant ALICE = address(0xA11CE);
    address private constant BOB = address(0xB0B);
    address private constant OPERATOR = address(0xC0FFEE);

    event Transfer(address indexed from, address indexed to, uint256 indexed tokenId);
    event Approval(address indexed owner, address indexed approved, uint256 indexed tokenId);
    event ApprovalForAll(address indexed owner, address indexed operator, bool approved);
    event WishReceiptMinted(uint256 indexed tokenId, address indexed contributor, uint256 indexed roundId);

    function setUp() public {
        nft = new WishReceiptHarness();
    }

    function testCollectionAndInterfaces() public view {
        assertEq(nft.name(), "changeme");
        assertEq(nft.symbol(), "CHANGE");
        assertEq(nft.totalSupply(), 0);
        assertEq(nft.MAX_WISH_LENGTH(), 160);
        assertTrue(nft.supportsInterface(type(IERC165).interfaceId));
        assertTrue(nft.supportsInterface(type(IERC721).interfaceId));
        assertTrue(nft.supportsInterface(type(IERC721Metadata).interfaceId));
        assertFalse(nft.supportsInterface(0xffffffff));
        assertFalse(nft.supportsInterface(0x00000000));
        assertFalse(nft.supportsInterface(0x2a55205a)); // ERC-2981 royalties
        assertFalse(nft.supportsInterface(0x780e9d63)); // ERC-721 enumerable
    }

    function testInterfaceQueryFitsERC165GasBudget() public view {
        (bool ok, bytes memory result) =
            address(nft).staticcall{gas: 30_000}(abi.encodeCall(IERC165.supportsInterface, (type(IERC721).interfaceId)));
        assertTrue(ok);
        assertTrue(abi.decode(result, (bool)));
    }

    function testMintRecordsProvenanceAndEvents() public {
        vm.expectEmit(true, true, true, true, address(nft));
        emit Transfer(address(0), ALICE, 1);
        vm.expectEmit(true, true, true, true, address(nft));
        emit WishReceiptMinted(1, ALICE, 42);
        uint256 id = nft.mint(ALICE, 42, "more blue, please!");
        assertEq(id, 1);
        assertEq(nft.totalSupply(), 1);
        assertEq(nft.ownerOf(id), ALICE);
        assertEq(nft.balanceOf(ALICE), 1);
        _assertReceipt(id, ALICE, 42, "more blue, please!");
    }

    function testSequentialIDsAndRepeatedWishesAreIndependent() public {
        for (uint256 i; i < 32; ++i) {
            address contributor = i % 2 == 0 ? ALICE : BOB;
            assertEq(nft.mint(contributor, i / 2, "a tiny garden"), i + 1);
            _assertReceipt(i + 1, contributor, i / 2, "a tiny garden");
        }
        assertEq(nft.totalSupply(), 32);
        assertEq(nft.balanceOf(ALICE), 16);
        assertEq(nft.balanceOf(BOB), 16);
    }

    function testZeroAndFullWidthRoundIDs() public {
        uint256 zeroRound = nft.mint(ALICE, 0, "a");
        uint256 hugeRound = nft.mint(ALICE, type(uint256).max, "b");
        _assertReceipt(zeroRound, ALICE, 0, "a");
        _assertReceipt(hugeRound, ALICE, type(uint256).max, "b");
        string memory json = _decodeTokenURI(nft.tokenURI(hugeRound));
        assertEq(
            vm.parseJsonString(json, ".attributes[1].value"),
            "115792089237316195423570985008687907853269984665640564039457584007913129639935"
        );
    }

    function testZeroRecipientRevertsWithoutConsumingID() public {
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InvalidReceiver.selector, address(0)));
        nft.mint(address(0), 7, "a valid wish");
        assertEq(nft.totalSupply(), 0);
        _expectMissingReceipt(1);
        assertEq(nft.mint(ALICE, 7, "another wish"), 1);
    }

    function testEmptyAndWhitespaceOnlyWishesRevert() public {
        vm.expectRevert(WishReceipt.EmptyWish.selector);
        nft.mint(ALICE, 7, "");
        vm.expectRevert(WishReceipt.EmptyWish.selector);
        nft.mint(ALICE, 7, " ");
        vm.expectRevert(WishReceipt.EmptyWish.selector);
        nft.mint(ALICE, 7, _repeat(0x20, 160));
        assertEq(nft.totalSupply(), 0);
    }

    function testLengthBoundariesAndStorageBoundaries() public {
        uint256[8] memory lengths = [uint256(1), 30, 31, 32, 33, 63, 64, 160];
        for (uint256 i; i < lengths.length; ++i) {
            string memory wish = _repeat(0x61, lengths[i]);
            uint256 id = nft.mint(ALICE, 1, wish);
            _assertReceipt(id, ALICE, 1, wish);
            assertEq(vm.parseJsonString(_decodeTokenURI(nft.tokenURI(id)), ".description"), wish);
        }
        vm.expectRevert(abi.encodeWithSelector(WishReceipt.WishTooLong.selector, 161, 160));
        nft.mint(ALICE, 1, _repeat(0x61, 161));
        assertEq(nft.totalSupply(), lengths.length);
    }

    function testAllowlistExhaustivelyForEveryByte() public {
        // The test oracle uses a literal alphabet, independent of production's range checks.
        bytes memory alphabet = bytes("abcdefghijklmnopqrstuvwxyz0123456789 .,!?'-:;()");
        for (uint256 i; i < 256; ++i) {
            bytes1 c = bytes1(uint8(i));
            bool allowed;
            for (uint256 j; j < alphabet.length; ++j) {
                if (alphabet[j] == c) allowed = true;
            }
            string memory wish = string(abi.encodePacked("a", c));
            if (!allowed) {
                vm.expectRevert(abi.encodeWithSelector(WishReceipt.InvalidWishCharacter.selector, 1, c));
            }
            nft.mint(ALICE, 1, wish);
        }
        assertEq(nft.totalSupply(), alphabet.length);
    }

    function testUppercaseControlMarkupAndUnicodeRejected() public {
        _rejectWish("Hello", 0, 0x48);
        _rejectWish("a\nb", 1, 0x0a);
        _rejectWish("a\tb", 1, 0x09);
        _rejectWish("a\rb", 1, 0x0d);
        _rejectWish("a\"b", 1, 0x22);
        _rejectWish("a\\b", 1, 0x5c);
        _rejectWish("<script>", 0, 0x3c);
        _rejectWish("a/b", 1, 0x2f);
        _rejectWish("a_b", 1, 0x5f);
        _rejectWish(unicode"café", 3, 0xc3);
        _rejectWish(unicode"a💙", 1, 0xf0);
        _rejectWish(string(hex"610062"), 1, 0x00);
        assertEq(nft.totalSupply(), 0);
    }

    function testLeadingAndTrailingSpacesArePreserved() public {
        string memory wish = "  a little blue  ";
        uint256 id = nft.mint(ALICE, 1, wish);
        _assertReceipt(id, ALICE, 1, wish);
        assertEq(vm.parseJsonString(_decodeTokenURI(nft.tokenURI(id)), ".description"), wish);
    }

    function testPunctuationAloneIsNonWhitespace() public {
        nft.validateWish(".");
        uint256 id = nft.mint(ALICE, 1, "! ? , . ' - : ; ( )");
        assertEq(nft.ownerOf(id), ALICE);
    }

    function testValidatorDoesNotMintOrChangeState() public view {
        nft.validateWish("a tiny garden, please!");
        assertEq(nft.totalSupply(), 0);
    }

    function testRejectedMintLeavesNoPartialReceiptOrGap() public {
        assertEq(nft.mint(ALICE, 1, "first"), 1);
        vm.expectRevert(abi.encodeWithSelector(WishReceipt.InvalidWishCharacter.selector, 3, bytes1(0x3c)));
        nft.mint(BOB, 2, "bad<");
        assertEq(nft.totalSupply(), 1);
        assertEq(nft.balanceOf(BOB), 0);
        _expectMissingReceipt(2);
        assertEq(nft.mint(BOB, 2, "second"), 2);
        _assertReceipt(1, ALICE, 1, "first");
        _assertReceipt(2, BOB, 2, "second");
    }

    function testExactMetadataEncodingAgainstIndependentVector() public {
        uint256 id = nft.mint(ALICE, 7, "more blue, please!");
        // Fixed vector computed with Python's standard-library json/base64 encoding.
        string memory expected = string.concat(
            "data:application/json;base64,",
            "eyJuYW1lIjoiY2hhbmdlbWUgIzEiLCJkZXNjcmlwdGlvbiI6Im1vcmUgYmx1ZSwgcGxlYXNlISIsImF0dHJpYnV0ZXMiOlt7",
            "InRyYWl0X3R5cGUiOiJDb250cmlidXRvciIsInZhbHVlIjoiMHgwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAw",
            "MGExMWNlIn0seyJ0cmFpdF90eXBlIjoiUm91bmQiLCJ2YWx1ZSI6IjcifV19"
        );
        assertEq(nft.tokenURI(id), expected);
    }

    function testMetadataIsPlainJSONAndHasAllOriginalFields() public {
        string memory wish = "a-z 0-9 . , ! ? ' - : ; ( )";
        uint256 id = nft.mint(ALICE, 123, wish);
        string memory json = _decodeTokenURI(nft.tokenURI(id));
        assertEq(vm.parseJsonString(json, ".name"), "changeme #1");
        assertEq(vm.parseJsonString(json, ".description"), wish);
        assertEq(vm.parseJsonString(json, ".attributes[0].trait_type"), "Contributor");
        assertEq(vm.parseJsonString(json, ".attributes[0].value"), "0x00000000000000000000000000000000000a11ce");
        assertEq(vm.parseJsonString(json, ".attributes[1].trait_type"), "Round");
        assertEq(vm.parseJsonString(json, ".attributes[1].value"), "123");
    }

    function testMissingTokenQueriesRevert() public {
        for (uint256 id; id < 2; ++id) {
            bytes memory expected = abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, id);
            vm.expectRevert(expected);
            nft.ownerOf(id);
            vm.expectRevert(expected);
            nft.getApproved(id);
            vm.expectRevert(expected);
            nft.tokenURI(id);
            _expectMissingReceipt(id);
        }
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InvalidOwner.selector, address(0)));
        nft.balanceOf(address(0));
    }

    function testOwnerTransferPreservesReceiptAndMetadata() public {
        uint256 id = nft.mint(ALICE, 7, "more tiny stars");
        string memory uri = nft.tokenURI(id);
        vm.expectEmit(true, true, true, true, address(nft));
        emit Transfer(ALICE, BOB, id);
        vm.prank(ALICE);
        nft.transferFrom(ALICE, BOB, id);
        assertEq(nft.ownerOf(id), BOB);
        assertEq(nft.balanceOf(ALICE), 0);
        assertEq(nft.balanceOf(BOB), 1);
        _assertReceipt(id, ALICE, 7, "more tiny stars");
        assertEq(nft.tokenURI(id), uri);
        vm.prank(BOB);
        nft.transferFrom(BOB, ALICE, id);
        assertEq(nft.totalSupply(), 1);
        assertEq(nft.tokenURI(id), uri);
    }

    function testPerTokenApprovalEnablesTransferAndIsCleared() public {
        uint256 id = nft.mint(ALICE, 7, "a little pond");
        vm.expectEmit(true, true, true, true, address(nft));
        emit Approval(ALICE, OPERATOR, id);
        vm.prank(ALICE);
        nft.approve(OPERATOR, id);
        assertEq(nft.getApproved(id), OPERATOR);
        vm.prank(OPERATOR);
        nft.transferFrom(ALICE, BOB, id);
        assertEq(nft.getApproved(id), address(0));
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InsufficientApproval.selector, OPERATOR, id));
        vm.prank(OPERATOR);
        nft.transferFrom(BOB, ALICE, id);
        _assertReceipt(id, ALICE, 7, "a little pond");
    }

    function testPerTokenApprovalRevocation() public {
        uint256 id = nft.mint(ALICE, 1, "a");
        vm.startPrank(ALICE);
        nft.approve(OPERATOR, id);
        nft.approve(address(0), id);
        vm.stopPrank();
        assertEq(nft.getApproved(id), address(0));
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InsufficientApproval.selector, OPERATOR, id));
        vm.prank(OPERATOR);
        nft.transferFrom(ALICE, BOB, id);
    }

    function testOperatorApprovalAndRevocation() public {
        uint256 first = nft.mint(ALICE, 1, "first");
        uint256 second = nft.mint(ALICE, 1, "second");
        vm.expectEmit(true, true, false, true, address(nft));
        emit ApprovalForAll(ALICE, OPERATOR, true);
        vm.prank(ALICE);
        nft.setApprovalForAll(OPERATOR, true);
        assertTrue(nft.isApprovedForAll(ALICE, OPERATOR));
        vm.prank(OPERATOR);
        nft.transferFrom(ALICE, BOB, first);
        vm.prank(OPERATOR);
        nft.approve(BOB, second);
        assertEq(nft.getApproved(second), BOB);
        vm.prank(ALICE);
        nft.setApprovalForAll(OPERATOR, false);
        assertFalse(nft.isApprovedForAll(ALICE, OPERATOR));
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InsufficientApproval.selector, OPERATOR, second));
        vm.prank(OPERATOR);
        nft.transferFrom(ALICE, BOB, second);
    }

    function testUnrelatedAccountCannotApproveOrTransfer() public {
        uint256 id = nft.mint(ALICE, 1, "a");
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InvalidApprover.selector, BOB));
        vm.prank(BOB);
        nft.approve(OPERATOR, id);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InsufficientApproval.selector, BOB, id));
        vm.prank(BOB);
        nft.transferFrom(ALICE, BOB, id);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InsufficientApproval.selector, BOB, id));
        vm.prank(BOB);
        nft.safeTransferFrom(ALICE, BOB, id);
        assertEq(nft.ownerOf(id), ALICE);
    }

    function testTokenApprovedAccountCannotGrantFurtherApprovals() public {
        uint256 id = nft.mint(ALICE, 1, "a");
        vm.prank(ALICE);
        nft.approve(OPERATOR, id);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InvalidApprover.selector, OPERATOR));
        vm.prank(OPERATOR);
        nft.approve(BOB, id);
        assertEq(nft.getApproved(id), OPERATOR);
    }

    function testZeroOperatorRejected() public {
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InvalidOperator.selector, address(0)));
        vm.prank(ALICE);
        nft.setApprovalForAll(address(0), true);
    }

    function testIncorrectFromAndZeroDestinationRevertAtomically() public {
        uint256 id = nft.mint(ALICE, 1, "a");
        vm.prank(ALICE);
        nft.approve(OPERATOR, id);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721IncorrectOwner.selector, BOB, id, ALICE));
        vm.prank(OPERATOR);
        nft.transferFrom(BOB, OPERATOR, id);
        assertEq(nft.ownerOf(id), ALICE);
        assertEq(nft.getApproved(id), OPERATOR);
        assertEq(nft.balanceOf(ALICE), 1);
        assertEq(nft.balanceOf(OPERATOR), 0);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InvalidReceiver.selector, address(0)));
        vm.prank(ALICE);
        nft.transferFrom(ALICE, address(0), id);
        assertEq(nft.totalSupply(), 1);
    }

    function testSelfTransferPreservesBalanceAndClearsApproval() public {
        uint256 id = nft.mint(ALICE, 1, "a");
        vm.startPrank(ALICE);
        nft.approve(OPERATOR, id);
        nft.transferFrom(ALICE, ALICE, id);
        vm.stopPrank();
        assertEq(nft.ownerOf(id), ALICE);
        assertEq(nft.balanceOf(ALICE), 1);
        assertEq(nft.getApproved(id), address(0));
    }

    function testSafeTransferToEOA() public {
        uint256 id = nft.mint(ALICE, 1, "a");
        vm.prank(ALICE);
        nft.safeTransferFrom(ALICE, BOB, id);
        assertEq(nft.ownerOf(id), BOB);
    }

    function testSafeTransferPassesOperatorFromIDAndData() public {
        AcceptingWishReceiver receiver = new AcceptingWishReceiver();
        uint256 id = nft.mint(ALICE, 9, "a cozy cabin");
        bytes memory data = hex"0123abcd00";
        vm.prank(ALICE);
        nft.approve(OPERATOR, id);
        vm.prank(OPERATOR);
        nft.safeTransferFrom(ALICE, address(receiver), id, data);
        assertEq(receiver.calls(), 1);
        assertEq(receiver.token(), address(nft));
        assertEq(receiver.operator(), OPERATOR);
        assertEq(receiver.from(), ALICE);
        assertEq(receiver.tokenId(), id);
        assertEq(receiver.data(), data);
        assertEq(receiver.ownerDuringCallback(), address(receiver));
        assertEq(receiver.wishDuringCallback(), "a cozy cabin");
        assertEq(nft.getApproved(id), address(0));
        _assertReceipt(id, ALICE, 9, "a cozy cabin");
    }

    function testSafeTransferOverloadPassesEmptyData() public {
        AcceptingWishReceiver receiver = new AcceptingWishReceiver();
        uint256 id = nft.mint(ALICE, 1, "a");
        vm.prank(ALICE);
        nft.safeTransferFrom(ALICE, address(receiver), id);
        assertEq(receiver.operator(), ALICE);
        assertEq(receiver.data().length, 0);
        assertEq(receiver.calls(), 1);
    }

    function testSafeTransferRejectsMissingReceiverAndWrongSelector() public {
        address[2] memory receivers = [address(new NoWishReceiver()), address(new WrongWishReceiver())];
        uint256 id = nft.mint(ALICE, 7, "a tiny meadow");
        string memory originalURI = nft.tokenURI(id);
        vm.prank(ALICE);
        nft.approve(OPERATOR, id);
        for (uint256 i; i < receivers.length; ++i) {
            vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InvalidReceiver.selector, receivers[i]));
            vm.prank(OPERATOR);
            nft.safeTransferFrom(ALICE, receivers[i], id);
            assertEq(nft.ownerOf(id), ALICE);
            assertEq(nft.balanceOf(ALICE), 1);
            assertEq(nft.balanceOf(receivers[i]), 0);
            assertEq(nft.getApproved(id), OPERATOR);
            assertEq(nft.tokenURI(id), originalURI);
        }
    }

    function testSafeTransferBubblesReceiverRevert() public {
        RevertingWishReceiver receiver = new RevertingWishReceiver();
        uint256 id = nft.mint(ALICE, 1, "a");
        vm.expectRevert(abi.encodeWithSelector(RevertingWishReceiver.Refused.selector, id));
        vm.prank(ALICE);
        nft.safeTransferFrom(ALICE, address(receiver), id);
        assertEq(nft.ownerOf(id), ALICE);
        assertEq(nft.balanceOf(address(receiver)), 0);
    }

    function testSafeTransferHandlesEmptyReceiverRevert() public {
        EmptyRevertingWishReceiver receiver = new EmptyRevertingWishReceiver();
        uint256 id = nft.mint(ALICE, 1, "a");
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InvalidReceiver.selector, address(receiver)));
        vm.prank(ALICE);
        nft.safeTransferFrom(ALICE, address(receiver), id);
        assertEq(nft.ownerOf(id), ALICE);
    }

    function testReceiverMayForwardWithoutChangingProvenance() public {
        ForwardingWishReceiver receiver = new ForwardingWishReceiver(BOB);
        uint256 id = nft.mint(ALICE, 7, "more flowers");
        string memory originalURI = nft.tokenURI(id);
        vm.prank(ALICE);
        nft.safeTransferFrom(ALICE, address(receiver), id);
        assertEq(nft.ownerOf(id), BOB);
        assertEq(nft.balanceOf(address(receiver)), 0);
        assertEq(nft.balanceOf(BOB), 1);
        _assertReceipt(id, ALICE, 7, "more flowers");
        assertEq(nft.tokenURI(id), originalURI);
        assertEq(nft.totalSupply(), 1);
    }

    function testMintDoesNotCallRecipient() public {
        AcceptingWishReceiver receiver = new AcceptingWishReceiver();
        uint256 id = nft.mint(address(receiver), 1, "a");
        assertEq(nft.ownerOf(id), address(receiver));
        assertEq(receiver.calls(), 0);
        _assertReceipt(id, address(receiver), 1, "a");
        RevertingWishReceiver rejector = new RevertingWishReceiver();
        uint256 second = nft.mint(address(rejector), 2, "b");
        assertEq(nft.ownerOf(second), address(rejector));
        assertEq(nft.totalSupply(), 2);
    }

    function testUnsafeTransferDoesNotCallReceiver() public {
        NoWishReceiver receiver = new NoWishReceiver();
        uint256 id = nft.mint(ALICE, 1, "a");
        vm.prank(ALICE);
        nft.transferFrom(ALICE, address(receiver), id);
        assertEq(nft.ownerOf(id), address(receiver));
        _assertReceipt(id, ALICE, 1, "a");
    }

    function testWorstLengthMintGasIsBounded() public {
        // Cold first mint, full-length persistent wish, no metadata stored redundantly.
        // Exercise both a letter and punctuation; neither may require costly parsing.
        for (uint256 i; i < 2; ++i) {
            WishReceiptHarness fresh = new WishReceiptHarness();
            string memory wish = _repeat(i == 0 ? bytes1(0x61) : bytes1(0x29), 160);
            uint256 beforeGas = gasleft();
            fresh.mint(ALICE, 1, wish);
            uint256 used = beforeGas - gasleft();
            emit log_named_uint("160-byte first mint gas (including harness call)", used);
            assertLt(used, 350_000);
        }
    }

    function testFuzzValidWishMetadataAndTransfer(uint256 seed, uint8 rawLength, uint256 roundId) public {
        uint256 length = bound(uint256(rawLength), 1, 160);
        bytes memory alphabet = bytes("abcdefghijklmnopqrstuvwxyz0123456789 .,!?'-:;()");
        bytes memory text = new bytes(length);
        text[0] = "a"; // ensure a non-space, including length=1
        for (uint256 i = 1; i < length; ++i) {
            text[i] = alphabet[uint256(keccak256(abi.encode(seed, i))) % alphabet.length];
        }
        string memory wish = string(text);
        uint256 id = nft.mint(ALICE, roundId, wish);
        string memory uri = nft.tokenURI(id);
        assertEq(vm.parseJsonString(_decodeTokenURI(uri), ".description"), wish);
        vm.prank(ALICE);
        nft.transferFrom(ALICE, BOB, id);
        _assertReceipt(id, ALICE, roundId, wish);
        assertEq(nft.tokenURI(id), uri);
        assertEq(nft.ownerOf(id), BOB);
        assertEq(nft.balanceOf(ALICE) + nft.balanceOf(BOB), nft.totalSupply());
    }

    function testFuzzOverlengthAlwaysReverts(uint16 rawLength) public {
        uint256 length = bound(uint256(rawLength), 161, 4096);
        string memory wish = _repeat(0x61, length);
        vm.expectRevert(abi.encodeWithSelector(WishReceipt.WishTooLong.selector, length, 160));
        nft.mint(ALICE, 1, wish);
        assertEq(nft.totalSupply(), 0);
    }

    function _assertReceipt(uint256 id, address contributor, uint256 roundId, string memory wish) private view {
        WishReceipt.Receipt memory original = nft.receipt(id);
        assertEq(original.contributor, contributor);
        assertEq(original.roundId, roundId);
        assertEq(original.wish, wish);
    }

    function _expectMissingReceipt(uint256 id) private {
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, id));
        nft.receipt(id);
    }

    function _rejectWish(string memory wish, uint256 index, bytes1 c) private {
        vm.expectRevert(abi.encodeWithSelector(WishReceipt.InvalidWishCharacter.selector, index, c));
        nft.mint(ALICE, 1, wish);
    }

    function _repeat(bytes1 c, uint256 count) private pure returns (string memory) {
        bytes memory result = new bytes(count);
        for (uint256 i; i < count; ++i) {
            result[i] = c;
        }
        return string(result);
    }

    /// @dev Independent test decoder; does not call the production Base64 library or use FFI.
    function _decodeTokenURI(string memory uri) private pure returns (string memory) {
        bytes memory input = bytes(uri);
        bytes memory prefix = bytes("data:application/json;base64,");
        require(input.length > prefix.length, "empty URI");
        for (uint256 i; i < prefix.length; ++i) {
            require(input[i] == prefix[i], "URI prefix");
        }
        uint256 encodedLength = input.length - prefix.length;
        require(encodedLength % 4 == 0, "base64 length");
        uint256 padding = input[input.length - 1] == "=" ? 1 : 0;
        if (input[input.length - 2] == "=") ++padding;
        bytes memory decoded = new bytes(encodedLength / 4 * 3 - padding);
        uint256 accumulator;
        uint256 bits;
        uint256 cursor;
        for (uint256 i = prefix.length; i < input.length - padding; ++i) {
            uint8 c = uint8(input[i]);
            uint256 value;
            if (c >= 65 && c <= 90) value = c - 65;
            else if (c >= 97 && c <= 122) value = c - 97 + 26;
            else if (c >= 48 && c <= 57) value = c - 48 + 52;
            else if (c == 43) value = 62;
            else if (c == 47) value = 63;
            else revert("base64 character");
            accumulator = (accumulator << 6) | value;
            bits += 6;
            if (bits >= 8) {
                bits -= 8;
                decoded[cursor++] = bytes1(uint8(accumulator >> bits));
            }
        }
        require(cursor == decoded.length, "base64 decoded length");
        require((accumulator & ((uint256(1) << bits) - 1)) == 0, "noncanonical base64 padding");
        return string(decoded);
    }
}
