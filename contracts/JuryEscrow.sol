
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title JuryEscrow
/// @author Quorum Team
/// @notice A decentralized milestone-based escrow system for freelance work.
/// @dev
/// Clients deposit AVAX into the contract and release payments as freelancers
/// complete individual milestones. If a disagreement occurs, three selected
/// jurors vote to decide how the disputed milestone funds are distributed.
///
/// Jurors must maintain a minimum stake to participate. Depending on the
/// outcome, jurors may receive rewards or lose part of their stake.
///
/// IMPORTANT: This is a hackathon prototype, not an audited production contract.
/// Juror selection currently uses blockhash-based pseudo-randomness, which is
/// potentially manipulable. A production deployment should use a secure
/// randomness solution such as Chainlink VRF.
contract JuryEscrow {
    // -------------------------------------------------------------------------
    // Constants
    // -------------------------------------------------------------------------

    /// @notice Protocol fee charged on freelancer milestone payments (1%).
    uint256 public constant FEE_BPS = 100;

    /// @notice Minimum AVAX stake required to qualify as a juror.
    uint256 public constant MIN_STAKE = 0.02 ether;

    /// @notice Amount potentially slashed from an unsuccessful juror.
    uint256 public constant SLASH = 0.005 ether;

    /// @notice Fee paid by the client when opening a dispute.
    /// @dev The fee is distributed to winning jurors, or returned to the
    /// client if the dispute ends in a tie.
    uint256 public constant DISPUTE_FEE = 0.01 ether;

    /// @notice Number of jurors selected for each dispute.
    uint256 public constant PANEL = 3;

    // Job state identifiers.
    uint8 private constant ACTIVE = 0;
    uint8 private constant DISPUTED = 1;
    uint8 private constant DONE = 2;

    // -------------------------------------------------------------------------
    // Immutable configuration
    // -------------------------------------------------------------------------

    /// @notice Time allowed for the client to review a submitted milestone.
    /// @dev Measured in seconds. The constructor determines this value.
    uint256 public immutable reviewPeriod;

    /// @notice Time allowed for jurors to vote on a dispute.
    /// @dev Measured in seconds. The constructor determines this value.
    uint256 public immutable votePeriod;

    /// @notice Contract deployer, authorized to collect accumulated protocol fees.
    /// @dev The owner cannot directly withdraw users' escrow funds.
    address public immutable owner;

    // -------------------------------------------------------------------------
    // Data structures
    // -------------------------------------------------------------------------

    /// @notice Represents a freelance job funded through milestone payments.
    struct Job {
        address client;
        address freelancer;
        uint64 deadline;    // Deadline for submitting the current unstarted milestone.
        uint64 submittedAt; // Timestamp of submission; zero means not submitted.
        uint8 next;         // Index of the current milestone.
        uint8 state;        // ACTIVE, DISPUTED, or DONE.
        uint256[] amounts; // Amount allocated to each milestone.
    }

    /// @notice Stores the voting information for an individual dispute.
    struct Dispute {
        uint64 end;             // Timestamp when the voting period ends.
        uint8 fVotes;           // Votes in favor of the freelancer.
        uint8 cVotes;           // Votes in favor of the client.
        address[3] jurors;      // Three selected jurors.
        mapping(address => uint8) vote; // 0 = no vote, 1 = freelancer, 2 = client.
        bool reasonsRequired;   // Snapshot of `reasonsRequired` when the dispute opened.
        bool resolved;          // Set by resolve(); reasons can be published after it.
        mapping(address => bytes32) reasonHash; // sha-256 of each juror's reason record.
        mapping(address => string) reasonCid;   // Where that record was published.
    }

    // -------------------------------------------------------------------------
    // Storage
    // -------------------------------------------------------------------------

    /// @dev All jobs created through the contract.
    Job[] private _jobs;

    /// @dev Dispute information indexed by unique dispute ID.
    mapping(uint256 => Dispute) private _disp;

    /// @notice Total number of disputes created.
    uint256 public disputeCount;

    /// @notice Maps a job ID to its most recent dispute ID.
    mapping(uint256 => uint256) public currentDisputeId;

    /// @dev List of addresses that have registered as jurors.
    /// @dev Addresses remain in this list even after leaving the juror pool.
    address[] private _jurorList;

    /// @dev Prevents the same address from being added to the juror list twice.
    mapping(address => bool) private _listed;

    /// @notice AVAX currently staked by each juror.
    mapping(address => uint256) public stake;

    /// @notice Number of unresolved disputes assigned to each juror.
    mapping(address => uint256) public activeCases;

    /// @notice Funds available for withdrawal by each address.
    /// @dev Uses a pull-payment model instead of sending funds during resolution.
    mapping(address => uint256) public balance;

    /// @notice Accumulated protocol fees awaiting collection by the owner.
    uint256 public treasury;

    /// @notice When true, disputes opened from now on only accept votes that
    /// carry a reason hash (voteWithReason). Off by default; set by the owner.
    /// @dev Each dispute keeps the value it opened with, so changing it never
    /// changes the rules of a vote already in progress.
    bool public reasonsRequired;

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    /// @notice Emitted when a new freelance job is created.
    event JobCreated(
        uint256 indexed id,
        address indexed client,
        address indexed freelancer,
        uint256 total,
        string title
    );

    /// @notice Emitted when a freelancer submits a milestone.
    event Submitted(uint256 indexed id, uint8 milestone);

    /// @notice Emitted when a milestone payment is released.
    event Released(uint256 indexed id, uint8 milestone, uint256 amount);

    /// @notice Emitted when a client opens a dispute.
    event Disputed(uint256 indexed id, uint8 milestone);

    /// @notice Emitted when a dispute is resolved.
    /// @dev winner: 1 = freelancer, 2 = client, 0 = tie.
    event Resolved(uint256 indexed id, uint8 winner);

    /// @notice A juror committed to a reason when voting. Only the hash is
    /// public until the dispute is resolved, so jurors can't copy each other.
    event ReasonCommitted(uint256 indexed id, uint256 indexed disputeId, address indexed juror, bytes32 reasonHash);

    /// @notice After resolution, a juror published the record behind its hash.
    event ReasonPublished(uint256 indexed disputeId, address indexed juror, bytes32 reasonHash, string cid);

    /// @notice The owner turned required reasons on or off for new disputes.
    event ReasonsRequiredSet(bool required);

    // -------------------------------------------------------------------------
    // Custom errors
    // -------------------------------------------------------------------------

    error BadInput();
    error NotAllowed();
    error BadState();
    error TooLate();
    error TooEarly();
    error WrongAmount();
    error NotEnoughJurors();
    error AlreadyVoted();
    error VotingClosed();
    error VotingOpen();
    error ActiveCases();
    error ZeroAmount();
    error PayFailed();
    error ReasonRequired();

    // -------------------------------------------------------------------------
    // Constructor
    // -------------------------------------------------------------------------

    /// @notice Initializes the escrow contract.
    /// @param reviewPeriod_ Time allowed for milestone review, in seconds.
    /// @param votePeriod_ Time allowed for dispute voting, in seconds.
    constructor(uint256 reviewPeriod_, uint256 votePeriod_) {
        if (reviewPeriod_ == 0 || votePeriod_ == 0) revert BadInput();

        reviewPeriod = reviewPeriod_;
        votePeriod = votePeriod_;
        owner = msg.sender;
    }

    // -------------------------------------------------------------------------
    // Job management
    // -------------------------------------------------------------------------

    /// @notice Creates a funded freelance job with one or more milestones.
    /// @param freelancer Address of the freelancer assigned to the job.
    /// @param amounts AVAX amounts allocated to individual milestones.
    /// @param duration Time allowed for the freelancer to submit the current
    /// milestone, measured in seconds.
    /// @param title Job title emitted in the JobCreated event.
    /// @return id Unique ID assigned to the newly created job.
    /// @dev The total of all milestone amounts must exactly equal msg.value.
    function createJob(
        address freelancer,
        uint256[] calldata amounts,
        uint64 duration,
        string calldata title
    ) external payable returns (uint256 id) {
        if (freelancer == address(0) || freelancer == msg.sender) {
            revert BadInput();
        }

        if (amounts.length == 0 || amounts.length > 5) revert BadInput();

        uint256 total;

        for (uint256 i; i < amounts.length; ++i) {
            if (amounts[i] == 0) revert BadInput();
            total += amounts[i];
        }

        if (total != msg.value) revert WrongAmount();

        id = _jobs.length;
        _jobs.push();

        Job storage j = _jobs[id];

        j.client = msg.sender;
        j.freelancer = freelancer;
        j.deadline = uint64(block.timestamp) + duration;

        for (uint256 i; i < amounts.length; ++i) {
            j.amounts.push(amounts[i]);
        }

        emit JobCreated(id, msg.sender, freelancer, total, title);
    }

    /// @notice Submits the current milestone for client review.
    /// @param id ID of the freelance job.
    /// @dev Only the assigned freelancer can submit, and submission must
    /// occur before the job deadline.
    function submit(uint256 id) external {
        Job storage j = _jobs[id];

        if (msg.sender != j.freelancer) revert NotAllowed();
        if (j.state != ACTIVE || j.submittedAt != 0) revert BadState();
        if (block.timestamp > j.deadline) revert TooLate();

        j.submittedAt = uint64(block.timestamp);

        emit Submitted(id, j.next);
    }

    /// @notice Allows the client to approve a submitted milestone.
    /// @param id ID of the freelance job.
    /// @dev Approval releases the current milestone payment to the freelancer,
    /// minus the protocol fee.
    function approve(uint256 id) external {
        Job storage j = _jobs[id];

        if (msg.sender != j.client) revert NotAllowed();
        if (j.state != ACTIVE || j.submittedAt == 0) revert BadState();

        _release(id, j);
    }

    /// @notice Allows the freelancer to release a milestone if the client
    /// does not respond within the review period.
    /// @param id ID of the freelance job.
    function forceRelease(uint256 id) external {
        Job storage j = _jobs[id];

        if (msg.sender != j.freelancer) revert NotAllowed();
        if (j.state != ACTIVE || j.submittedAt == 0) revert BadState();

        if (block.timestamp < uint256(j.submittedAt) + reviewPeriod) {
            revert TooEarly();
        }

        _release(id, j);
    }

    /// @notice Allows the client to reclaim funds for milestones that were
    /// never submitted before the job deadline.
    /// @param id ID of the freelance job.
    /// @dev Reclaiming is only possible when the current milestone has not
    /// been submitted and the job is still active.
    function reclaim(uint256 id) external {
        Job storage j = _jobs[id];

        if (msg.sender != j.client) revert NotAllowed();
        if (j.state != ACTIVE || j.submittedAt != 0) revert BadState();
        if (block.timestamp <= j.deadline) revert TooEarly();

        uint256 rest;

        for (uint256 i = j.next; i < j.amounts.length; ++i) {
            rest += j.amounts[i];
        }

        j.state = DONE;
        balance[msg.sender] += rest;
    }

    // -------------------------------------------------------------------------
    // Dispute management
    // -------------------------------------------------------------------------

    /// @notice Opens a dispute over the currently submitted milestone.
    /// @param id ID of the freelance job.
    /// @dev Only the client can open a dispute during the review period.
    /// The client must pay the exact dispute fee. Three eligible jurors are
    /// selected and the job enters the DISPUTED state.
    function dispute(uint256 id) external payable {
        Job storage j = _jobs[id];

        if (msg.sender != j.client) revert NotAllowed();
        if (j.state != ACTIVE || j.submittedAt == 0) revert BadState();

        if (block.timestamp >= uint256(j.submittedAt) + reviewPeriod) {
            revert TooLate();
        }

        if (msg.value != DISPUTE_FEE) revert WrongAmount();

        uint256 disputeId = ++disputeCount;
        currentDisputeId[id] = disputeId;

        _pick(disputeId, j.client, j.freelancer);

        _disp[disputeId].end = uint64(block.timestamp + votePeriod);
        _disp[disputeId].reasonsRequired = reasonsRequired;

        j.state = DISPUTED;

        emit Disputed(id, j.next);
    }

    /// @notice Allows a selected juror to vote on a dispute.
    /// @param id ID of the freelance job.
    /// @param forFreelancer True votes in favor of the freelancer; false votes
    /// in favor of the client.
    /// @dev Each selected juror can vote only once and must vote before the
    /// voting period ends.
    function vote(uint256 id, bool forFreelancer) external {
        if (_disp[currentDisputeId[id]].reasonsRequired) revert ReasonRequired();
        _vote(id, forFreelancer);
    }

    /// @notice Votes and commits to a written reason in one transaction.
    /// @param reasonHash sha-256 of the juror's reason record (what evidence
    /// they read, what decided it). The record itself stays off chain until
    /// the dispute is resolved; see publishReason.
    function voteWithReason(uint256 id, bool forFreelancer, bytes32 reasonHash) external {
        if (reasonHash == bytes32(0)) revert BadInput();
        _vote(id, forFreelancer);
        uint256 disputeId = currentDisputeId[id];
        _disp[disputeId].reasonHash[msg.sender] = reasonHash;
        emit ReasonCommitted(id, disputeId, msg.sender, reasonHash);
    }

    /// @notice After resolution, points to where the reason record behind the
    /// juror's committed hash can be fetched. Anyone can check that the record
    /// hashes to the value committed with the vote.
    function publishReason(uint256 disputeId, string calldata cid) external {
        Dispute storage d = _disp[disputeId];
        if (!d.resolved) revert BadState();
        bytes32 h = d.reasonHash[msg.sender];
        if (h == bytes32(0)) revert NotAllowed();
        if (bytes(cid).length == 0 || bytes(cid).length > 128) revert BadInput();
        d.reasonCid[msg.sender] = cid;
        emit ReasonPublished(disputeId, msg.sender, h, cid);
    }

    /// @notice Turns required reasons on or off for disputes opened from now on.
    function setReasonsRequired(bool required) external {
        if (msg.sender != owner) revert NotAllowed();
        reasonsRequired = required;
        emit ReasonsRequiredSet(required);
    }

    function _vote(uint256 id, bool forFreelancer) private {
        uint256 disputeId = currentDisputeId[id];
        Dispute storage d = _disp[disputeId];

        if (_jobs[id].state != DISPUTED) revert BadState();
        if (block.timestamp >= d.end) revert VotingClosed();
        if (d.vote[msg.sender] != 0) revert AlreadyVoted();

        if (
            msg.sender != d.jurors[0] &&
            msg.sender != d.jurors[1] &&
            msg.sender != d.jurors[2]
        ) {
            revert NotAllowed();
        }

        if (forFreelancer) {
            d.vote[msg.sender] = 1;
            d.fVotes++;
        } else {
            d.vote[msg.sender] = 2;
            d.cVotes++;
        }
    }

    /// @notice Resolves a dispute after the voting period has ended.
    /// @param id ID of the freelance job.
    /// @dev A side wins when at least two of the three jurors vote for it.
    /// If neither side receives two votes, the outcome is treated as a tie.
    ///
    /// Freelancer victory: milestone funds are released to the freelancer.
    /// Client victory: milestone funds are returned to the client.
    /// Tie: milestone funds are divided equally between both parties.
    ///
    /// Winning jurors share the dispute fee and any slashed stake.
    /// In a tie, the dispute fee is returned to the client and no jurors
    /// are slashed.
    function resolve(uint256 id) external {
        Job storage j = _jobs[id];

        uint256 disputeId = currentDisputeId[id];
        Dispute storage d = _disp[disputeId];

        if (j.state != DISPUTED) revert BadState();
        if (block.timestamp < d.end) revert VotingOpen();

        d.resolved = true;

        uint256 amt = j.amounts[j.next];

        uint8 win = d.fVotes >= 2 ? 1 : (d.cVotes >= 2 ? 2 : 0);

        if (win == 1) {
            _toFreelancer(j.freelancer, amt);
        } else if (win == 2) {
            balance[j.client] += amt;
        } else {
            balance[j.freelancer] += amt / 2;
            balance[j.client] += amt - amt / 2;
        }

        uint256 pool = DISPUTE_FEE;
        uint256 winners;

        // Release each juror's active case and calculate penalties/rewards.
        for (uint256 i; i < PANEL; ++i) {
            address a = d.jurors[i];

            activeCases[a]--;

            // No juror penalties or rewards are applied in a tie.
            if (win == 0) continue;

            if (d.vote[a] == win) {
                winners++;
            } else {
                // Losing votes and abstentions are treated the same.
                uint256 cut = stake[a] < SLASH ? stake[a] : SLASH;

                stake[a] -= cut;
                pool += cut;
            }
        }

        if (win == 0) {
            balance[j.client] += DISPUTE_FEE;
        } else {
            uint256 share = pool / winners;

            // Credit each winning juror's share to their withdrawable balance.
            for (uint256 i; i < PANEL; ++i) {
                if (d.vote[d.jurors[i]] == win) {
                    balance[d.jurors[i]] += share;
                }
            }
        }

        emit Resolved(id, win);

        _advance(j);
    }

    // -------------------------------------------------------------------------
    // Juror registration and staking
    // -------------------------------------------------------------------------

    /// @notice Registers the caller as a juror or increases their existing stake.
    /// @dev A juror must have at least MIN_STAKE to be eligible for selection.
    function joinJurors() external payable {
        if (msg.value == 0) revert ZeroAmount();

        stake[msg.sender] += msg.value;

        // Add the address to the juror list only on its first registration.
        if (!_listed[msg.sender]) {
            _listed[msg.sender] = true;
            _jurorList.push(msg.sender);
        }
    }

    /// @notice Removes the caller's stake from the juror pool.
    /// @dev Jurors cannot leave while they are assigned to unresolved disputes.
    /// The withdrawn stake is credited to their internal balance.
    function leaveJurors() external {
        if (activeCases[msg.sender] != 0) revert ActiveCases();

        uint256 s = stake[msg.sender];

        if (s == 0) revert ZeroAmount();

        stake[msg.sender] = 0;
        balance[msg.sender] += s;
    }

    // -------------------------------------------------------------------------
    // Withdrawals and protocol fees
    // -------------------------------------------------------------------------

    /// @notice Withdraws the caller's accumulated funds.
    /// @dev Uses the checks-effects-interactions pattern: the internal balance
    /// is cleared before sending AVAX. A failed transfer reverts the transaction.
    function withdraw() external {
        uint256 a = balance[msg.sender];

        if (a == 0) revert ZeroAmount();

        balance[msg.sender] = 0;

        (bool ok, ) = payable(msg.sender).call{value: a}("");

        if (!ok) revert PayFailed();
    }

    /// @notice Transfers accumulated protocol fees into the owner's withdrawable
    /// balance.
    /// @dev The owner must call withdraw() separately to receive the AVAX.
    function collectFees() external {
        if (msg.sender != owner) revert NotAllowed();

        balance[owner] += treasury;
        treasury = 0;
    }

    // -------------------------------------------------------------------------
    // View functions
    // -------------------------------------------------------------------------

    /// @notice Returns the total number of jobs created.
    function jobCount() external view returns (uint256) {
        return _jobs.length;
    }

    /// @notice Returns all stored information for a job.
    /// @param id ID of the freelance job.
    function getJob(uint256 id) external view returns (Job memory) {
        return _jobs[id];
    }

    /// @notice Returns the jurors and voting information for a job's current
    /// or most recent dispute.
    /// @param id ID of the freelance job.
    /// @param user Address whose recorded vote should be returned.
    /// @return jurors Addresses of the three selected jurors.
    /// @return fVotes Number of votes in favor of the freelancer.
    /// @return cVotes Number of votes in favor of the client.
    /// @return end Timestamp when the voting period ends.
    /// @return myVote The supplied user's vote: 0 = none, 1 = freelancer,
    /// 2 = client.
    function getDispute(
        uint256 id,
        address user
    )
        external
        view
        returns (
            address[3] memory jurors,
            uint8 fVotes,
            uint8 cVotes,
            uint64 end,
            uint8 myVote
        )
    {
        uint256 disputeId = currentDisputeId[id];
        Dispute storage d = _disp[disputeId];

        return (
            d.jurors,
            d.fVotes,
            d.cVotes,
            d.end,
            d.vote[user]
        );
    }

    /// @notice Reason state of a dispute, in the order of its jurors.
    /// @return required Whether this dispute only accepted votes with a reason.
    /// @return resolved Whether the dispute was resolved (reasons can be published).
    /// @return hashes Each juror's committed reason hash (zero = none).
    /// @return cids Where each juror published its record ("" = not yet).
    function getReasons(uint256 disputeId)
        external
        view
        returns (bool required, bool resolved, bytes32[3] memory hashes, string[3] memory cids)
    {
        Dispute storage d = _disp[disputeId];
        for (uint256 i; i < PANEL; ++i) {
            hashes[i] = d.reasonHash[d.jurors[i]];
            cids[i] = d.reasonCid[d.jurors[i]];
        }
        return (d.reasonsRequired, d.resolved, hashes, cids);
    }

    // -------------------------------------------------------------------------
    // Internal functions
    // -------------------------------------------------------------------------

    /// @dev Releases the current milestone and advances the job.
    /// @param id ID of the freelance job.
    /// @param j Storage reference to the job being updated.
    function _release(uint256 id, Job storage j) private {
        uint256 amt = j.amounts[j.next];

        _toFreelancer(j.freelancer, amt);

        emit Released(id, j.next, amt);

        _advance(j);
    }

    /// @dev Credits a freelancer with a milestone payment after deducting
    /// the protocol fee.
    /// @param to Address receiving the freelancer payment.
    /// @param amt Gross milestone amount.
    function _toFreelancer(address to, uint256 amt) private {
        uint256 fee = (amt * FEE_BPS) / 10_000;

        treasury += fee;
        balance[to] += amt - fee;
    }

    /// @dev Advances the job to its next milestone or marks it as completed.
    /// Resets the submission timestamp for the next milestone.
    /// @param j Storage reference to the job being updated.
    function _advance(Job storage j) private {
        j.next++;
        j.submittedAt = 0;

        j.state = j.next == j.amounts.length ? DONE : ACTIVE;
    }

    /// @dev Selects three eligible jurors for a dispute.
    /// @param disputeId Unique ID of the dispute being assigned.
    /// @param client Address of the client.
    /// @param freelancer Address of the freelancer.
    ///
    /// @notice Eligible jurors must:
    /// - Have at least MIN_STAKE.
    /// - Not be the client.
    /// - Not be the freelancer.
    ///
    /// @dev Selection starts at a pseudo-random index derived from the previous
    /// block hash and dispute ID, then scans the juror list sequentially.
    /// This approach is suitable only for a prototype because blockhash-based
    /// selection is not secure randomness.
    function _pick(
        uint256 disputeId,
        address client,
        address freelancer
    ) private {
        uint256 n = _jurorList.length;

        if (n < PANEL) revert NotEnoughJurors();

        uint256 start = uint256(
            keccak256(
                abi.encodePacked(blockhash(block.number - 1), disputeId)
            )
        ) % n;

        uint256 got;

        Dispute storage d = _disp[disputeId];

        for (uint256 k; k < n && got < PANEL; ++k) {
            address a = _jurorList[(start + k) % n];

            if (
                stake[a] >= MIN_STAKE &&
                a != client &&
                a != freelancer
            ) {
                d.jurors[got++] = a;
                activeCases[a]++;
            }
        }

        if (got < PANEL) revert NotEnoughJurors();
    }
}
