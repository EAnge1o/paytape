// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ReceiptRegistry} from "../../src/ReceiptRegistry.sol";
import {SettlementEscrow} from "../../src/SettlementEscrow.sol";
import {IEIP3009} from "../../src/IEIP3009.sol";
import {MockUSDC} from "../MockUSDC.sol";

/// @notice Handler driving random settle/claim/dispute/resolve sequences.
/// @dev    The handler is the escrow arbiter and usually the payee, so it can
///         exercise every path directly. Payer signatures come from fixed
///         throwaway keys held by the handler.
contract EscrowHandler is Test {
    MockUSDC internal usdc;
    SettlementEscrow internal escrow;
    ReceiptRegistry internal receipts;
    uint64 internal constant WINDOW = 30 minutes;

    uint256[3] internal PAYER_KEYS;

    bytes32[] internal _settled;
    bytes32[] internal _disputed;
    mapping(bytes32 receiptId => uint256 idx) internal _payerIdx;
    mapping(bytes32 receiptId => uint256 amount) internal _amountOf;

    // Ghost bookkeeping — what the world believes the escrow holds.
    uint256 internal ghostLocked;
    uint256 internal ghostSettled;
    uint256 internal _settleCalls;

    constructor(MockUSDC _usdc, ReceiptRegistry _receipts, SettlementEscrow _escrow) {
        usdc = _usdc;
        receipts = _receipts;
        escrow = _escrow;
        PAYER_KEYS[0] = 0x1111;
        PAYER_KEYS[1] = 0x2222;
        PAYER_KEYS[2] = 0x3333;
        for (uint256 i; i < 3; i++) {
            usdc.mint(vm.addr(PAYER_KEYS[i]), 10_000e6);
        }
    }

    function _swapRemove(bytes32[] storage arr, uint256 i) internal {
        arr[i] = arr[arr.length - 1];
        arr.pop();
    }

    function handler_settle(uint256 seed) external {
        uint256 payerIdx = seed % 3;
        uint256 amount = 1e6 * (1 + seed % 10);
        if (seed % 5 == 0) vm.warp(block.timestamp + seed % 1000);

        IEIP3009.TransferWithAuthorization memory auth = IEIP3009.TransferWithAuthorization({
            from: vm.addr(PAYER_KEYS[payerIdx]),
            to: address(escrow),
            value: amount,
            validAfter: block.timestamp - 1,
            validBefore: block.timestamp + 10 minutes,
            nonce: keccak256(abi.encode(_settleCalls++))
        });
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                usdc.DOMAIN_SEPARATOR(),
                keccak256(
                    abi.encode(
                        usdc.TRANSFER_WITH_AUTHORIZATION_TYPEHASH(),
                        auth.from,
                        auth.to,
                        auth.value,
                        auth.validAfter,
                        auth.validBefore,
                        auth.nonce
                    )
                )
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PAYER_KEYS[payerIdx], digest);
        SettlementEscrow.Sig memory sig = SettlementEscrow.Sig(v, r, s);

        try escrow.settle(auth, sig, address(this), "https://inv.test/x", bytes32(seed)) returns (
            bytes32 receiptId
        ) {
            _settled.push(receiptId);
            _payerIdx[receiptId] = payerIdx;
            _amountOf[receiptId] = amount;
            ghostLocked += amount;
            ghostSettled += 1;
        } catch {}
    }

    function handler_claim(uint256 seed) external {
        if (_settled.length == 0) return;
        vm.warp(block.timestamp + seed % (2 * WINDOW));
        uint256 i = seed % _settled.length;
        bytes32 receiptId = _settled[i];
        try escrow.claim(receiptId) {
            ghostLocked -= _amountOf[receiptId];
            _swapRemove(_settled, i);
        } catch {
            // Deadline may not have passed yet — leave in queue.
        }
    }

    function handler_dispute(uint256 seed) external {
        if (_settled.length == 0) return;
        uint256 i = seed % _settled.length;
        bytes32 receiptId = _settled[i];
        uint256 payerIdx = _payerIdx[receiptId];
        vm.prank(vm.addr(PAYER_KEYS[payerIdx]));
        try escrow.dispute(receiptId, "handler dispute") {
            _disputed.push(receiptId);
            _swapRemove(_settled, i);
        } catch {
            // Window closed — not disputable anymore.
        }
    }

    function handler_resolve(uint256 seed) external {
        if (_disputed.length == 0) return;
        uint256 i = seed % _disputed.length;
        bytes32 receiptId = _disputed[i];
        bool refund = seed % 2 == 0;
        escrow.resolve(receiptId, refund);
        ghostLocked -= _amountOf[receiptId];
        _swapRemove(_disputed, i);
    }

    function settledCount() external view returns (uint256) {
        return _settled.length;
    }

    function ghostLockedPublic() external view returns (uint256) {
        return ghostLocked;
    }

    function ghostSettledPublic() external view returns (uint256) {
        return ghostSettled;
    }
}

/// @notice Global invariants over arbitrary random lifecycles.
contract EscrowInvariantTest is Test {
    MockUSDC internal usdc;
    ReceiptRegistry internal receipts;
    SettlementEscrow internal escrow;
    EscrowHandler internal handler;

    function setUp() public {
        usdc = new MockUSDC();

        address escrowFuture = computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        receipts = new ReceiptRegistry(escrowFuture);
        escrow = new SettlementEscrow(address(usdc), address(receipts), 30 minutes);

        handler = new EscrowHandler(usdc, receipts, escrow);
        escrow.setArbiter(address(handler));
        targetContract(address(handler));
    }

    /// The escrow's asset balance must equal its own accounting.
    function invariant_BalanceEqualsLocked() public view {
        assertEq(usdc.balanceOf(address(escrow)), escrow.lockedAmount(), "balance != lockedAmount");
    }

    /// The handler's ghost accounting must match the contract's.
    function invariant_GhostLockedMatches() public view {
        assertEq(escrow.lockedAmount(), handlerGhostLocked(), "ghost drift");
    }

    /// Every settled payment mints exactly one soulbound receipt.
    function invariant_ReceiptSupplyMatchesSettles() public view {
        assertEq(receipts.totalSupply(), handlerGhostSettled(), "supply != settles");
    }

    /// Funds cannot vanish: in-escrow USDC equals the sum of live deals.
    function invariant_SettledQueueConsistent() public view {
        // The handler queues only deals that are Settled or Disputed (locked).
        // Everything else must have paid out, so total conservation holds.
        assertEq(usdc.balanceOf(address(escrow)), handlerGhostLocked(), "escrow != ghost");
    }

    // The invariant runner calls public view functions on this contract, so we
    // expose the ghost values through read-only getters.
    function handlerGhostLocked() public view returns (uint256) {
        return handler.ghostLockedPublic();
    }

    function handlerGhostSettled() public view returns (uint256) {
        return handler.ghostSettledPublic();
    }
}
