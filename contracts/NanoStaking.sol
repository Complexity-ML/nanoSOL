// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Staking registry with permissionless, signed BFT double-vote evidence.
/// @dev No owner or privileged slasher. Uses the exact Nano/BFT/Vote RLP signing domain.
contract NanoStaking {
    uint256 public constant MIN_STAKE = 10_000 ether;
    uint256 public constant LOCK_BLOCKS = 100;
    uint256 public constant EVIDENCE_BLOCKS = 100;
    /// @notice Bound on retained registry entries, including exiting validators until they withdraw.
    /// @dev Sized from the measured cost of the native C++ registry sync (~7.3k gas and ~80 ms
    /// per 1000 entries with 100-entry pages). Genesis stakingQueryRules v3 must carry the same value.
    uint256 public constant MAX_VALIDATORS = 1000;
    uint256 private constant HALF_ORDER = 0x7fffffffffffffffffffffffffffffff5d576e7357a4501ddfe92f46681b20a0;
    bytes32 public genesisHash;
    uint256 public chainId;
    struct Deposit { uint256 amount; uint256 registeredAt; uint256 lockedUntil; uint256 exitAt; bool active; }
    struct Vote { uint64 height; uint64 round; uint8 step; bytes32 validatorSetHash; bytes32 blockHash; bool nil; address validator; bytes signature; }
    struct ValidatorEntry { address validator; uint256 stake; bool active; }
    mapping(address => Deposit) private deposits;
    mapping(address => uint256) private positions;
    mapping(address => mapping(uint64 => bool)) public penalizedHeight;
    address[] private validators;
    uint256 public activeValidators;
    uint256 public forfeitedStake;
    bool private entered;
    event Registered(address indexed validator, uint256 amount, uint256 lockedUntil);
    event StakeAdded(address indexed validator, uint256 amount, uint256 lockedUntil);
    event ExitRequested(address indexed validator, uint256 withdrawAfter);
    event Slashed(address indexed validator, uint64 indexed height, uint256 amount);
    event Withdrawn(address indexed validator, uint256 amount);
    modifier nonReentrant() { require(!entered, "reentrant call"); entered = true; _; entered = false; }
    constructor() payable {
        // BLOCKHASH authenticates the actual chain; caller cannot pick a foreign domain.
        require(block.number > 0 && block.number <= 256, "deploy within genesis window");
        genesisHash = blockhash(0); require(genesisHash != bytes32(0), "missing genesis");
        chainId = block.chainid;
        _register(msg.sender, msg.value);
    }
    function registerValidator() external payable nonReentrant { _register(msg.sender, msg.value); }
    function _register(address who, uint256 amount) private {
        require(amount >= MIN_STAKE, "stake below minimum"); require(positions[who] == 0, "already registered");
        // Every retained entry counts; withdrawStake() frees the slot. Exits, penalties and withdrawals never check it.
        require(validators.length < MAX_VALIDATORS, "validator limit reached");
        deposits[who] = Deposit(amount, block.number, block.number + LOCK_BLOCKS, 0, true);
        validators.push(who); positions[who] = validators.length; ++activeValidators;
        emit Registered(who, amount, block.number + LOCK_BLOCKS);
    }
    function addStake() external payable nonReentrant {
        Deposit storage d = deposits[msg.sender];
        require(positions[msg.sender] != 0 && d.exitAt == 0, "not accepting stake"); require(msg.value > 0, "zero deposit");
        d.amount += msg.value; d.lockedUntil = block.number + LOCK_BLOCKS;
        if (!d.active && d.amount >= MIN_STAKE) { d.active = true; ++activeValidators; }
        emit StakeAdded(msg.sender, msg.value, d.lockedUntil);
    }
    function requestExit() external nonReentrant {
        Deposit storage d = deposits[msg.sender]; require(positions[msg.sender] != 0 && d.exitAt == 0, "not exiting");
        if (d.active) { require(activeValidators > 1, "last validator"); d.active = false; --activeValidators; }
        d.exitAt = block.number;
        emit ExitRequested(msg.sender, _withdrawAfter(d));
    }
    function _withdrawAfter(Deposit storage d) private view returns (uint256) {
        uint256 afterEvidence = d.exitAt + EVIDENCE_BLOCKS + 1;
        return afterEvidence > d.lockedUntil ? afterEvidence : d.lockedUntil;
    }
    function withdrawStake() external nonReentrant {
        uint256 pos = positions[msg.sender]; Deposit storage d = deposits[msg.sender];
        require(pos != 0 && d.exitAt != 0, "exit required"); require(block.number >= _withdrawAfter(d), "stake locked");
        uint256 amount = d.amount; address last = validators[validators.length - 1];
        validators[pos - 1] = last; positions[last] = pos; validators.pop(); delete positions[msg.sender]; delete deposits[msg.sender];
        (bool ok,) = payable(msg.sender).call{value: amount}(""); require(ok, "withdrawal transfer failed"); emit Withdrawn(msg.sender, amount);
    }
    function reportDoubleVote(Vote calldata a, Vote calldata b) external nonReentrant {
        require(a.validator == b.validator && a.height == b.height && a.round == b.round && a.step == b.step && a.validatorSetHash == b.validatorSetHash, "different vote slots");
        require(a.nil != b.nil || a.blockHash != b.blockHash, "same vote");
        Deposit storage d = deposits[a.validator];
        require(positions[a.validator] != 0 && a.height >= d.registeredAt && a.height < block.number, "outside registration");
        require(d.exitAt == 0 || a.height <= d.exitAt, "after exit");
        require(block.number - a.height <= EVIDENCE_BLOCKS, "evidence expired");
        require(!penalizedHeight[a.validator][a.height], "height already penalized");
        require(_signedBy(a) == a.validator && _signedBy(b) == a.validator, "invalid signature");
        // At most one 10% penalty per validator/height, independent of proof order/round/step.
        penalizedHeight[a.validator][a.height] = true;
        uint256 penalty = d.amount / 10; d.amount -= penalty; forfeitedStake += penalty;
        // Forfeited funds stay irretrievably locked; no caller or administrator receives them.
        if (d.active && d.amount < MIN_STAKE) { d.active = false; --activeValidators; }
        emit Slashed(a.validator, a.height, penalty);
    }
    function _signedBy(Vote calldata v) private view returns (address) {
        require(v.validator != address(0) && v.signature.length == 65, "signature shape");
        bytes32 r; bytes32 s; uint8 recovery;
        bytes calldata sig = v.signature;
        assembly { r := calldataload(sig.offset) s := calldataload(add(sig.offset, 32)) recovery := byte(0, calldataload(add(sig.offset, 64))) }
        require(recovery <= 1 && uint256(s) > 0 && uint256(s) <= HALF_ORDER, "noncanonical signature");
        address signer = ecrecover(voteSigningHash(v), recovery + 27, r, s); require(signer != address(0), "invalid recovery"); return signer;
    }
    function voteSigningHash(Vote calldata v) public view returns (bytes32) {
        require(v.height > 0 && (v.step == 1 || v.step == 2), "invalid vote domain");
        require(!v.nil || v.blockHash == bytes32(0), "noncanonical nil");
        bytes memory first = bytes.concat(_rlp(bytes("Nano/BFT/Vote")), _uint(1), _uint(chainId), _rlp(abi.encodePacked(genesisHash)), _uint(v.height), _uint(v.round));
        bytes memory rest = bytes.concat(_uint(v.step), _rlp(abi.encodePacked(v.validatorSetHash)), _rlp(v.nil ? bytes("") : abi.encodePacked(v.blockHash)), _rlp(abi.encodePacked(v.validator)));
        bytes memory body = bytes.concat(first, rest);
        return keccak256(bytes.concat(_prefix(body.length, 0xc0), body));
    }
    function _uint(uint256 value) private pure returns (bytes memory) {
        if (value == 0) return hex"80";
        uint256 n; uint256 tmp = value; while (tmp != 0) { ++n; tmp >>= 8; }
        bytes memory out = new bytes(n); for (uint256 i = n; i != 0; ) { out[--i] = bytes1(uint8(value)); value >>= 8; }
        return _rlp(out);
    }
    function _prefix(uint256 n, uint256 offset) private pure returns (bytes memory) {
        if (n <= 55) return abi.encodePacked(bytes1(uint8(offset + n)));
        uint256 count; uint256 tmp = n; while (tmp != 0) { ++count; tmp >>= 8; }
        bytes memory out = new bytes(count + 1); out[0] = bytes1(uint8(offset + 55 + count));
        for (uint256 i = count; i != 0; --i) { out[i] = bytes1(uint8(n)); n >>= 8; } return out;
    }
    function _rlp(bytes memory value) private pure returns (bytes memory) {
        if (value.length == 1 && uint8(value[0]) < 0x80) return value;
        return bytes.concat(_prefix(value.length, 0x80), value);
    }
    function getValidatorCount() external view returns (uint256) { return validators.length; }
    function getValidatorEntries(uint256 start, uint256 limit) external view returns (ValidatorEntry[] memory entries) {
        require(start <= validators.length, "page start out of range"); uint256 count = validators.length - start; if (limit < count) count = limit;
        entries = new ValidatorEntry[](count); for (uint256 i; i < count; ++i) { address who = validators[start + i]; entries[i] = ValidatorEntry(who, deposits[who].amount, deposits[who].active); }
    }
    function getValidators() external view returns (address[] memory) { return validators; }
    function getStake(address who) external view returns (uint256) { return deposits[who].amount; }
    function isValidator(address who) external view returns (bool) { return deposits[who].active; }
    function lockedUntil(address who) external view returns (uint256) { return deposits[who].lockedUntil; }
    function registrationBlock(address who) external view returns (uint256) { return deposits[who].registeredAt; }
    function exitBlock(address who) external view returns (uint256) { return deposits[who].exitAt; }
    function withdrawAfter(address who) external view returns (uint256) { require(deposits[who].exitAt != 0, "exit required"); return _withdrawAfter(deposits[who]); }
}
