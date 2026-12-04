// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {WrappedNano} from "../contracts/WrappedNano.sol";
import {NanoStaking} from "../contracts/NanoStaking.sol";
interface Vm {
    function deal(address who, uint256 amount) external;
    function roll(uint256 height) external;
    function setBlockhash(uint256 height, bytes32 hash) external;
    function prank(address who) external;
    function expectRevert() external;
    function addr(uint256 key) external returns (address);
    function sign(uint256 key, bytes32 digest) external returns (uint8, bytes32, bytes32);
}
contract RefusingRecipient {
    WrappedNano private immutable token;
    constructor(WrappedNano value) { token = value; }
    function deposit() external payable { token.deposit{value: msg.value}(); }
    function withdraw(uint256 value) external { token.withdraw(value); }
    receive() external payable { revert("refund refused"); }
}
contract NanoSecurityTest {
    Vm constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    receive() external payable {}
    function testWrappedDepositAndWithdrawal() external {
        vm.deal(address(this), 2 ether);
        WrappedNano token = new WrappedNano();
        token.deposit{value: 1 ether}();
        require(token.totalSupply() == 1 ether && address(token).balance == 1 ether, "backing");
        token.withdraw(0.5 ether);
        require(token.totalSupply() == 0.5 ether && token.balanceOf(address(this)) == 0.5 ether && address(token).balance == 0.5 ether, "withdrawal");
    }
    function testRefusedWithdrawalIsAtomic() external {
        vm.deal(address(this), 1 ether);
        WrappedNano token = new WrappedNano();
        RefusingRecipient recipient = new RefusingRecipient(token);
        recipient.deposit{value: 1 ether}();
        vm.expectRevert(); recipient.withdraw(1 ether);
        require(token.balanceOf(address(recipient)) == 1 ether && token.totalSupply() == 1 ether && address(token).balance == 1 ether, "atomic refund");
    }
    function staking() private returns (NanoStaking) {
        vm.roll(1); vm.setBlockhash(0, keccak256("synthetic genesis")); vm.deal(address(this), 20000 ether);
        return new NanoStaking{value: 10000 ether}();
    }
    function testLastActiveValidatorCannotExit() external {
        NanoStaking registry = staking();
        require(registry.genesisHash() == keccak256("synthetic genesis"), "genesis binding");
        vm.expectRevert(); registry.requestExit();
        require(registry.activeValidators() == 1 && registry.getStake(address(this)) == 10000 ether, "last member intact");
    }
    function signed(NanoStaking registry, uint256 key, bytes32 blockHash) private returns (NanoStaking.Vote memory v) {
        v = NanoStaking.Vote(2, 0, 1, keccak256("fixture set"), blockHash, false, vm.addr(key), "");
        (uint8 recovery, bytes32 r, bytes32 s) = vm.sign(key, registry.voteSigningHash(v));
        v.signature = abi.encodePacked(r, s, recovery - 27);
    }
    function testDoubleVotePenaltyAndDelayedExit() external {
        NanoStaking registry = staking(); uint256 key = 12345; address validator = vm.addr(key);
        vm.deal(validator, 10000 ether); vm.roll(2); vm.prank(validator); registry.registerValidator{value: 10000 ether}();
        NanoStaking.Vote memory a = signed(registry, key, keccak256("block a"));
        NanoStaking.Vote memory b = signed(registry, key, keccak256("block b"));
        vm.roll(3); registry.reportDoubleVote(a, b);
        require(registry.getStake(validator) == 9000 ether && registry.forfeitedStake() == 1000 ether && !registry.isValidator(validator), "penalty");
        vm.expectRevert(); registry.reportDoubleVote(b, a);
        vm.prank(validator); registry.requestExit();
        vm.expectRevert(); vm.prank(validator); registry.withdrawStake();
        vm.roll(104); vm.prank(validator); registry.withdrawStake();
        require(validator.balance == 9000 ether && registry.getStake(validator) == 0 && address(registry).balance == 11000 ether, "refund principal only");
    }
    function testValidatorCapCountsExitingUntilWithdrawal() external {
        NanoStaking registry = staking(); uint256 cap = registry.MAX_VALIDATORS();
        vm.roll(2);
        for (uint256 i = 1; i < cap; ++i) { address who = vm.addr(1000 + i); vm.deal(who, 10000 ether); vm.prank(who); registry.registerValidator{value: 10000 ether}(); }
        require(registry.getValidatorCount() == cap, "filled");
        address late = vm.addr(999); vm.deal(late, 10000 ether);
        vm.expectRevert(); vm.prank(late); registry.registerValidator{value: 10000 ether}();
        // Exit, penalty and stake top-up stay available at the cap.
        uint256 key = 1001; address member = vm.addr(key);
        NanoStaking.Vote memory a = signed(registry, key, keccak256("block a"));
        NanoStaking.Vote memory b = signed(registry, key, keccak256("block b"));
        vm.roll(3); registry.reportDoubleVote(a, b);
        vm.deal(member, 1000 ether); vm.prank(member); registry.addStake{value: 1000 ether}();
        vm.prank(member); registry.requestExit();
        // An exiting entry still holds its slot until withdrawal.
        vm.expectRevert(); vm.prank(late); registry.registerValidator{value: 10000 ether}();
        vm.roll(200); vm.prank(member); registry.withdrawStake();
        require(registry.getValidatorCount() == cap - 1, "slot freed");
        vm.prank(late); registry.registerValidator{value: 10000 ether}();
        require(registry.getValidatorCount() == cap && registry.isValidator(late), "freed slot reused");
    }
}
