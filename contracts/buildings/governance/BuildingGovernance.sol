// SPDX-License-Identifier: MIT
// Compatible with OpenZeppelin Contracts ^5.0.0
pragma solidity 0.8.24;

import {GovernorUpgradeable} from "@openzeppelin/contracts-upgradeable/governance/GovernorUpgradeable.sol";
import {GovernorCountingSimpleUpgradeable} from "@openzeppelin/contracts-upgradeable/governance/extensions/GovernorCountingSimpleUpgradeable.sol";
import {GovernorVotesUpgradeable} from "@openzeppelin/contracts-upgradeable/governance/extensions/GovernorVotesUpgradeable.sol";
import {GovernorVotesQuorumFractionUpgradeable} from "@openzeppelin/contracts-upgradeable/governance/extensions/GovernorVotesQuorumFractionUpgradeable.sol";
import {IVotes} from "@openzeppelin/contracts/governance/utils/IVotes.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {BuildingGovernanceStorage} from "./BuildingGovernanceStorage.sol";
import {ISafe} from "./interfaces/ISafe.sol";
import {ITreasury} from "../../treasury/interfaces/ITreasury.sol";

contract BuildingGovernance is Initializable, GovernorUpgradeable, GovernorCountingSimpleUpgradeable, GovernorVotesUpgradeable, GovernorVotesQuorumFractionUpgradeable, OwnableUpgradeable, UUPSUpgradeable, BuildingGovernanceStorage {
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    // keccak256(abi.encode(uint256(keccak256("openzeppelin.storage.Governor")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant GovernorStorageLocation = 0x7c712897014dbe49c045ef1299aa2d5f9e67e48eea4403efa21f1e0f3ac0cb00;

    function _governorStorage() private pure returns (GovernorStorage storage $) {
        assembly {
            $.slot := GovernorStorageLocation
        }
    }

    function initialize(IVotes _token, string memory name, address /* initialOwner */, address treasury, address auditRegistry) public initializer {
        __Governor_init(name);
        __GovernorCountingSimple_init();
        __GovernorVotes_init(_token);
        __GovernorVotesQuorumFraction_init(1);
        // The Governor owns itself: any onlyOwner action (including
        // _authorizeUpgrade) must be invoked through the contract's own
        // execute() flow following a successful governance vote. This prevents
        // the deployer from unilaterally upgrading or reconfiguring the DAO.
        __Ownable_init(address(this));
        __UUPSUpgradeable_init();

        BuildingGovernanceData storage $ = _getBuildingGovernanceStorage();
        $.treasury = treasury;
        $.auditRegistry = auditRegistry;
        $.multisigThreshold = 500e6; // 500 USDC
    }

    function createTextProposal(ProposalLevel /*level*/, string memory description) public returns(uint256 proposalId) {
        // TODO: decide between multisig vote proposal or governor proposal giving the level
        // Multisig
        // GovernorVote

        // The empty call means no executable action is attached.
        return _createProposal(ProposalType.Text, address(0), 0, description);
    }

    function createPaymentProposal(uint256 amount, address to, string memory description) public returns (uint256 proposalId) {
        BuildingGovernanceData storage $ = _getBuildingGovernanceStorage();
        
        // Check if amount is below multisig threshold
        if (amount <= $.multisigThreshold && $.safeAddress != address(0)) {
            // Create multisig proposal
            return _createMultisigPaymentProposal(amount, to, description);
        } else {
            // Create DAO proposal
            return _createProposal(ProposalType.Payment, to, amount, description);
        }
    }

    function _createMultisigPaymentProposal(uint256 amount, address to, string memory description) internal returns (uint256 proposalId) {
        _checkProposalThreshold();

        // Generate a unique proposal ID for multisig proposals
        proposalId = uint256(keccak256(abi.encodePacked(
            block.timestamp,
            msg.sender,
            to,
            amount,
            description
        )));

        _storeProposal(proposalId, ProposalType.Payment, ProposalLevel.MultisigVote, to, amount, description);
    }

    function createChangeReserveProposal(uint256 amount, string memory description) public returns (uint256 proposalId) {
        return _createProposal(ProposalType.ChangeReserve, address(0), amount, description);
    }

    function createAddAuditorProposal(address auditor, string memory description) public returns (uint256 proposalId) {
        return _createAuditorProposal(ProposalType.AddAuditor, auditor, description);
    }

    function createRemoveAuditorProposal(address auditor, string memory description) public returns (uint256 proposalId) {
        return _createAuditorProposal(ProposalType.RemoveAuditor, auditor, description);
    }

    function _createAuditorProposal(ProposalType proposalType, address auditor, string memory description) internal returns (uint256) {
        require(auditor != address(0), "BuildingGovernance: Invalid auditor address");
        return _createProposal(proposalType, auditor, 0, description);
    }

    // Creates a proposal that is decided by the token holders
    function _createProposal(ProposalType proposalType, address to, uint256 amount, string memory description) internal returns (uint256 proposalId) {
        (address[] memory targets, uint256[] memory values, bytes[] memory calldatas) = _proposalCall(proposalType, to, amount);
        proposalId = propose(targets, values, calldatas, description);
        _storeProposal(proposalId, proposalType, ProposalLevel.GovernorVote, to, amount, description);
    }

    function _storeProposal(
        uint256 proposalId,
        ProposalType proposalType,
        ProposalLevel level,
        address to,
        uint256 amount,
        string memory description
    ) internal {
        _getBuildingGovernanceStorage().proposals[proposalId] = ProposalData({
            exists: true,
            proposalType: proposalType,
            to: to,
            amount: amount,
            descriptionHash: keccak256(bytes(description)),
            isMultisig: level == ProposalLevel.MultisigVote
        });

        emit ProposalDefined(proposalId, proposalType, level, msg.sender, to, amount);
    }

    // The call a proposal executes. It must be the same on creation and execution, the proposal ID depends on it.
    function _proposalCall(ProposalType proposalType, address to, uint256 amount) internal view returns (
        address[] memory targets,
        uint256[] memory values,
        bytes[] memory calldatas
    ) {
        BuildingGovernanceData storage $ = _getBuildingGovernanceStorage();
        targets = new address[](1);
        values = new uint256[](1);
        calldatas = new bytes[](1);

        if (proposalType == ProposalType.Payment) {
            targets[0] = $.treasury;
            calldatas[0] = _paymentCall(to, amount);
        } else if (proposalType == ProposalType.ChangeReserve) {
            targets[0] = $.treasury;
            calldatas[0] = abi.encodeWithSignature("setReserveAmount(uint256)", amount);
        } else if (proposalType != ProposalType.Text) {
            targets[0] = $.auditRegistry;
            calldatas[0] = abi.encodeWithSignature(
                proposalType == ProposalType.AddAuditor ? "addAuditor(address)" : "removeAuditor(address)",
                to
            );
        }
    }

    function _paymentCall(address to, uint256 amount) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("makePayment(address,uint256)", to, amount);
    }

    // Returns the proposal after checking that it exists and has the expected type
    function _getProposal(uint256 proposalId, ProposalType proposalType) internal view returns (ProposalData storage proposal) {
        proposal = _getBuildingGovernanceStorage().proposals[proposalId];
        require(proposal.exists, "BuildingGovernance: invalid proposal ID");
        require(proposal.proposalType == proposalType, "BuildingGovernance: invalid proposal type");
    }

    function _executeProposal(uint256 proposalId, ProposalType proposalType) internal {
        ProposalData storage proposal = _getProposal(proposalId, proposalType);
        require(!proposal.isMultisig, "BuildingGovernance: use executeMultisigPaymentProposal for multisig proposals");

        (address[] memory targets, uint256[] memory values, bytes[] memory calldatas) =
            _proposalCall(proposalType, proposal.to, proposal.amount);
        execute(targets, values, calldatas, proposal.descriptionHash);
    }

    function executePaymentProposal(uint256 proposalId) external {
        _executeProposal(proposalId, ProposalType.Payment);
    }

    function executeMultisigPaymentProposal(
        uint256 proposalId,
        bytes calldata signatures
    ) external {
        BuildingGovernanceData storage $ = _getBuildingGovernanceStorage();
        ProposalData storage proposal = _getProposal(proposalId, ProposalType.Payment);

        require(proposal.isMultisig, "BuildingGovernance: not a multisig proposal");
        require($.safeAddress != address(0), "BuildingGovernance: safe address not set");

        // Execute the transaction through the Safe
        bool success = ISafe($.safeAddress).execTransaction(
            $.treasury,           // to
            0,                    // value
            _paymentCall(proposal.to, proposal.amount), // data
            0,                    // operation (0 = call)
            0,                    // safeTxGas (0 = use default)
            0,                    // baseGas (0 = use default)
            0,                    // gasPrice (0 = use default)
            address(0),           // gasToken
            payable(address(0)),  // refundReceiver
            signatures            // signatures
        );

        require(success, "BuildingGovernance: multisig execution failed");
        
        emit MultisigProposalExecuted(proposalId, $.safeAddress, proposal.to, proposal.amount);
    }

    function executeTextProposal(uint256 proposalId) external {
        _executeProposal(proposalId, ProposalType.Text);
    }

    function executeChangeReserveProposal(uint256 proposalId) external {
        _executeProposal(proposalId, ProposalType.ChangeReserve);
    }

    function executeAddAuditorProposal(uint256 proposalId) external {
        _executeProposal(proposalId, ProposalType.AddAuditor);
    }

    function executeRemoveAuditorProposal(uint256 proposalId) external {
        _executeProposal(proposalId, ProposalType.RemoveAuditor);
    }

    function votingDelay() public pure override returns (uint256) {
        return 60; // 60 seconds delay
    }

    function votingPeriod() public pure override returns (uint256) {
        return 3600; // 1 hour voting period
    }

    // Anti-spam: creating a proposal takes 1% of the token supply in voting power
    function proposalThreshold() public view override returns (uint256) {
        uint256 threshold = IERC20(address(token())).totalSupply() / 100;
        return threshold == 0 ? 1 : threshold;
    }

    // Checks the current votes of the proposer. The Governor would check the votes one second ago,
    // which a token that counts in blocks can't look up.
    function _checkProposalThreshold() internal view {
        uint256 votes = token().getVotes(msg.sender);
        uint256 threshold = proposalThreshold();
        if (votes < threshold) revert GovernorInsufficientProposerVotes(msg.sender, votes, threshold);
    }

    function propose(
        address[] memory targets,
        uint256[] memory values,
        bytes[] memory calldatas,
        string memory description
    ) public override(GovernorUpgradeable) returns (uint256) {
        if (!_isValidDescriptionForProposer(msg.sender, description)) {
            revert GovernorRestrictedProposer(msg.sender);
        }
        _checkProposalThreshold();
        return _propose(targets, values, calldatas, description, msg.sender);
    }

    // Looks the votes up on the token's own clock. A failing lookup must revert: counting it as
    // 0 votes would use up the vote of the account without any effect.
    function _getVotes(
        address account,
        uint256 timepoint,
        bytes memory params
    ) internal view virtual override(GovernorUpgradeable, GovernorVotesUpgradeable) returns (uint256) {
        return super._getVotes(account, _tokenTimepoint(timepoint), params);
    }

    // The Governor runs on timestamps, but the token may count in blocks. The block of the snapshot
    // isn't known yet, so the votes are then taken at the creation of the proposal.
    function _storeTokenTimepoint(uint256 snapshot) internal {
        uint256 tokenClock = token().clock();
        if (tokenClock != block.timestamp) {
            _getBuildingGovernanceStorage().tokenTimepoints[snapshot] = tokenClock;
        }
    }

    // Translates a proposal snapshot into the clock of the token
    function _tokenTimepoint(uint256 timepoint) internal view returns (uint256) {
        uint256 tokenTimepoint = _getBuildingGovernanceStorage().tokenTimepoints[timepoint];
        return tokenTimepoint == 0 ? timepoint : tokenTimepoint;
    }

    // Override _propose function to user block.timestamp in order to work on hedera
    function _propose(
        address[] memory targets,
        uint256[] memory values,
        bytes[] memory calldatas,
        string memory description,
        address proposer
    ) internal override returns (uint256 proposalId) {
        GovernorStorage storage $ = _governorStorage();
        proposalId = hashProposal(targets, values, calldatas, keccak256(bytes(description)));

        if (targets.length != values.length || targets.length != calldatas.length || targets.length == 0) {
            revert GovernorInvalidProposalLength(targets.length, calldatas.length, values.length);
        }
        if ($._proposals[proposalId].voteStart != 0) {
            revert GovernorUnexpectedProposalState(proposalId, state(proposalId), bytes32(0));
        }

        uint256 snapshot = block.timestamp + votingDelay(); 
        uint256 duration = votingPeriod();

        ProposalCore storage proposal = $._proposals[proposalId];
        proposal.proposer = proposer;
        proposal.voteStart = SafeCast.toUint48(snapshot);
        proposal.voteDuration = SafeCast.toUint32(duration);

        _storeTokenTimepoint(snapshot);

        emit ProposalCreated(
            proposalId,
            proposer,
            targets,
            values,
            new string[](targets.length),
            calldatas,
            snapshot,
            snapshot + duration,
            description
        );

        // Using a named return variable to avoid stack too deep errors
    }
    
    // using timestamp as clock in order to work on hedera network
    function clock() public view virtual override(GovernorUpgradeable, GovernorVotesUpgradeable) returns (uint48) {
        return uint48(block.timestamp);
    }

    // using mode=timestamp as clock mode in order to work on hedera network
    function CLOCK_MODE() public pure virtual override(GovernorUpgradeable, GovernorVotesUpgradeable) returns (string memory) {
        return "mode=timestamp";
    }

    function _authorizeUpgrade(address newImplementation)
        internal
        override
        onlyOwner
    {}

    // The following functions are overrides required by Solidity.

    function quorum(uint256 timepoint)
        public
        view
        override(GovernorUpgradeable, GovernorVotesQuorumFractionUpgradeable)
        returns (uint256)
    {
        return (token().getPastTotalSupply(_tokenTimepoint(timepoint)) * quorumNumerator(timepoint)) / quorumDenominator();
    }


    // Configuration functions for multisig setup
    function setMultisigThreshold(uint256 threshold) external onlyOwner {
        BuildingGovernanceData storage $ = _getBuildingGovernanceStorage();
        $.multisigThreshold = threshold;
        emit MultisigThresholdUpdated(threshold);
    }

    function setSafeAddress(address safeAddress) external onlyOwner {
        BuildingGovernanceData storage $ = _getBuildingGovernanceStorage();
        address previousSafe = $.safeAddress;
        $.safeAddress = safeAddress;
        // A replaced Safe must not keep its access to the Treasury
        if (previousSafe != address(0) && previousSafe != safeAddress && $.treasury != address(0)) {
            ITreasury($.treasury).revokeGovernanceRole(previousSafe);
        }
        // Multisig payment proposals execute via the Safe and call back into
        // Treasury.makePayment, which is gated by GOVERNANCE_ROLE. Grant the
        // Safe that role here so multisig governance is actually executable.
        if (safeAddress != address(0) && $.treasury != address(0)) {
            ITreasury($.treasury).grantGovernanceRole(safeAddress);
        }
        emit SafeAddressUpdated(safeAddress);
    }

    function getMultisigThreshold() external view returns (uint256) {
        BuildingGovernanceData storage $ = _getBuildingGovernanceStorage();
        return $.multisigThreshold;
    }

    function getSafeAddress() external view returns (address) {
        BuildingGovernanceData storage $ = _getBuildingGovernanceStorage();
        return $.safeAddress;
    }
}

