// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import "./interfaces/IDepositorVoting.sol";

/// @notice One local, permissionless ballot system per chain. It has no owner, arbitrary calls,
/// upgrade path, rewards, custody or authority on economics/emergencies.
contract DepositorVoting is IDepositorSharesJournal {
    uint16 public constant interfaceVersion = 1;
    uint64 public constant MATURITY = 7 days;
    uint64 public constant OPEN_DELAY = 1 days;
    uint64 public constant VOTING_PERIOD = 7 days;
    uint64 public constant NOTICE = 3 days;
    uint64 public constant EXECUTION_WINDOW = 14 days;
    uint64 public constant REPROPOSAL_DELAY = 7 days;
    uint64 public constant PARAMETER_CHANGE_DELAY = 30 days;
    uint64 public constant PARAMETER_PROPOSAL_DELAY = PARAMETER_CHANGE_DELAY - OPEN_DELAY - VOTING_PERIOD - NOTICE;
    uint64 private constant MIN_VOTERS = 3;
    uint256 public constant MAX_BATCH = 256;

    IDepositorPoolRegistry public immutable registry;
    uint64 public clock;
    uint256 public proposalCount;
    bool private _entered;

    error Unauthorized();
    error InvalidPool();
    error InvalidParameter();
    error InvalidValue();
    error InvalidBatch();
    error MaturitiesPending(uint256 cursor);
    error NotEligible();
    error PendingProposal(uint256 proposalId);
    error TooEarly(uint256 timestamp);
    error NotVoting();
    error AlreadyVoted();
    error InvalidState();
    error StaleRevision();
    error ReentrantCall();

    enum Outcome {
        Pending,
        Accepted,
        Rejected,
        Tie,
        NoQuorum,
        Executed,
        Expired,
        Invalidated,
        Queued
    }
    enum Choice {
        Against,
        For,
        Abstain
    }

    struct Pool {
        address engine;
        address hedge;
        bytes32 modelId;
        uint64 generation;
        uint64 queueCursor;
        uint64 matureWallets;
        uint64 investedWallets;
        uint64 nextProposalAfter;
    }

    struct Holding {
        uint256 balance;
        uint64 positiveSince;
        uint64 generation;
        bool mature;
    }

    struct Checkpoint {
        uint64 clock;
        uint64 positiveSince;
        uint256 balance;
    }

    struct Maturity {
        address wallet;
        uint64 dueAt;
        uint64 generation;
    }

    struct Proposal {
        address pool;
        address proposer;
        bytes32 modelId;
        bytes32 contentHash;
        uint256 engineRevision;
        uint256 hedgeRevision;
        uint64 snapshot;
        uint64 referenceTime;
        uint64 startsAt;
        uint64 endsAt;
        uint64 executableAt;
        uint64 expiresAt;
        uint64 electorate;
        uint64 forVotes;
        uint64 againstVotes;
        uint64 abstentions;
        uint32 value;
        uint8 parameter;
        Outcome outcome;
    }
    mapping(address => mapping(address => bool)) public technicalAddress;
    mapping(address => Pool) public pools;
    mapping(address => mapping(address => Holding)) public holdings;
    mapping(address => mapping(address => Checkpoint[])) private _history;
    mapping(address => Maturity[]) private _maturities;
    mapping(uint256 => Proposal) private _proposals;
    mapping(uint256 => mapping(address => bool)) public hasVoted;
    mapping(address => uint256) public pendingProposal;
    // One waiting request per setting and per wallet, with proposal IDs defining FIFO order.
    mapping(address => mapping(uint8 => uint256)) public queuedSetting;
    mapping(address => mapping(address => uint256)) public queuedAuthor;
    mapping(address => mapping(uint8 => uint64)) private _retrySettingAfter;
    event ProposalQueued(uint256 indexed id, address indexed pool, address indexed proposer, uint8 parameter);
    mapping(bytes32 => uint64) public rejectedUntil;
    mapping(address => mapping(uint8 => uint64)) public lastParameterExecution;

    event PoolRegistered(address indexed pool, address indexed engine, address hedge, bytes32 modelId);
    event SharesRecorded(
        address indexed pool, address indexed wallet, uint256 balance, uint64 clock, uint64 positiveSince
    );
    event MaturitiesProcessed(address indexed pool, uint256 previousCursor, uint256 cursor, uint256 matureWallets);
    event ProposalCreated(
        uint256 indexed id,
        address indexed pool,
        address indexed proposer,
        uint8 parameter,
        uint32 value,
        uint64 snapshot,
        uint64 electorate,
        uint64 startsAt,
        uint64 endsAt,
        bytes32 contentHash
    );
    event VoteCast(uint256 indexed id, address indexed wallet, Choice choice);
    event ProposalFinalized(uint256 indexed id, Outcome outcome);
    event ParameterExecuted(uint256 indexed id, address indexed pool, uint8 parameter, uint32 value);

    modifier nonReentrant() {
        if (_entered) revert ReentrantCall();
        _entered = true;
        _;
        _entered = false;
    }

    constructor(address registryAddress) {
        if (registryAddress.code.length == 0) revert InvalidPool();
        registry = IDepositorPoolRegistry(registryAddress);
    }

    /// @notice Anyone can complete an authenticated new installation; existing links are never replaced.
    /// Register before the first mint, so every eligible share has a real on-chain origin.
    function registerPool(address vault, address engine, address hedge, bytes32 modelId) external nonReentrant {
        if (
            pools[vault].engine != address(0) || vault.code.length == 0 || engine.code.length == 0
                || modelId == bytes32(0) || !registry.isDepositorVotingPool(vault, engine, hedge, modelId)
        ) revert InvalidPool();
        IDepositorStrategyTarget target = IDepositorStrategyTarget(engine);
        if (
            target.owner() != vault || target.depositorVoting() != address(this) || target.hedgeManager() != hedge
                || IDepositorSharesProducer(vault).depositorVoting() != address(this)
                || IDepositorSharesProducer(vault).totalShares() != 0
        ) revert InvalidPool();
        uint8 profile = target.profile();
        if ((profile == 1) != (hedge != address(0)) || profile > 2) revert InvalidPool();
        if (
            hedge != address(0)
                && (hedge.code.length == 0 || IDepositorParameterTarget(hedge).depositorVoting() != address(this))
        ) revert InvalidPool();
        for (uint8 parameter; parameter < (hedge == address(0) ? 4 : 5); ++parameter) {
            (uint32 value, uint32 minimum, uint32 maximum, uint32 step) =
                IDepositorParameterTarget(parameter == 4 ? hedge : engine).depositorParameter(parameter);
            if (!_onGrid(value, minimum, maximum, step)) revert InvalidValue();
        }
        IDepositorTechnicalAddresses bindings = IDepositorTechnicalAddresses(vault);
        address[7] memory excluded = [
            vault,
            engine,
            hedge,
            target.rangeManager(),
            bindings.treasuryAddress(),
            bindings.botModule(),
            bindings.feeRebate()
        ];
        for (uint256 i; i < excluded.length; ++i) {
            technicalAddress[vault][excluded[i]] = true;
        }
        pools[vault].engine = engine;
        pools[vault].hedge = hedge;
        pools[vault].modelId = modelId;
        emit PoolRegistered(vault, engine, hedge, modelId);
    }

    function recordShares(address wallet, uint256 newBalance) external nonReentrant {
        Pool storage pool = pools[msg.sender];
        if (pool.engine == address(0)) revert Unauthorized();
        if (
            wallet == address(0) || wallet == address(0xdead) || wallet == msg.sender || wallet == pool.engine
                || wallet == pool.hedge || wallet == address(this) || wallet == address(registry)
                || technicalAddress[msg.sender][wallet]
        ) revert InvalidPool();
        Holding storage holding = holdings[msg.sender][wallet];
        if (newBalance == holding.balance) return;
        if (holding.balance == 0 && newBalance != 0) {
            holding.positiveSince = uint64(block.timestamp);
            holding.generation = ++pool.generation;
            ++pool.investedWallets;
            _maturities[msg.sender].push(Maturity(wallet, uint64(block.timestamp) + MATURITY, holding.generation));
        } else if (newBalance == 0) {
            --pool.investedWallets;
            uint256 waiting = queuedAuthor[msg.sender][wallet];
            if (waiting != 0) _discardQueued(waiting);
            uint256 active = pendingProposal[msg.sender];
            if (pool.investedWallets == 0 && active != 0) {
                _proposals[active].outcome = Outcome.Invalidated;
                delete pendingProposal[msg.sender];
                emit ProposalFinalized(active, Outcome.Invalidated);
            }
            if (holding.mature) --pool.matureWallets;
            holding.mature = false;
            holding.positiveSince = 0;
            // Invalidate every old queued entry even if a new deposit arrives at the same timestamp.
            holding.generation = ++pool.generation;
        }
        holding.balance = newBalance;
        uint64 point = ++clock;
        _history[msg.sender][wallet].push(Checkpoint(point, holding.positiveSince, newBalance));
        emit SharesRecorded(msg.sender, wallet, newBalance, point, holding.positiveSince);
    }

    function processMaturities(address vault, uint256 limit) external nonReentrant returns (uint256 processed) {
        if (limit == 0 || limit > MAX_BATCH) revert InvalidBatch();
        Pool storage pool = pools[vault];
        if (pool.engine == address(0)) revert InvalidPool();
        Maturity[] storage queue = _maturities[vault];
        uint256 previous = pool.queueCursor;
        uint256 cursor = previous;
        while (cursor < queue.length && processed < limit && queue[cursor].dueAt <= block.timestamp) {
            Maturity storage entry = queue[cursor++];
            Holding storage holding = holdings[vault][entry.wallet];
            if (holding.generation == entry.generation && holding.balance != 0 && !holding.mature) {
                holding.mature = true;
                ++pool.matureWallets;
            }
            ++processed;
        }
        pool.queueCursor = uint64(cursor);
        emit MaturitiesProcessed(vault, previous, cursor, pool.matureWallets);
    }

    function maturityQueue(address vault) external view returns (uint256 cursor, uint256 length, uint64 nextDueAt) {
        cursor = pools[vault].queueCursor;
        length = _maturities[vault].length;
        if (cursor < length) nextDueAt = _maturities[vault][cursor].dueAt;
    }

    function propose(address vault, uint8 parameter, uint32 value, bytes32 contentHash)
        external
        nonReentrant
        returns (uint256 id)
    {
        Pool storage pool = pools[vault];
        if (pool.engine == address(0) || pool.investedWallets == 0) revert InvalidPool();
        _release(vault);

        Maturity[] storage queue = _maturities[vault];
        if (pool.queueCursor < queue.length && queue[pool.queueCursor].dueAt <= block.timestamp) {
            revert MaturitiesPending(pool.queueCursor);
        }
        Holding storage holding = holdings[vault][msg.sender];
        if (!holding.mature || holding.balance == 0) revert NotEligible();
        if (parameter > 4 || (parameter == 4 && pool.hedge == address(0))) revert InvalidParameter();
        if (pool.matureWallets < MIN_VOTERS) revert NotEligible();
        (, uint64 nextProposalAt,) = parameterCooldown(vault, parameter);
        if (block.timestamp < nextProposalAt) revert TooEarly(nextProposalAt);

        (uint32 current, uint32 minimum, uint32 maximum, uint32 step) =
            IDepositorParameterTarget(parameter == 4 ? pool.hedge : pool.engine).depositorParameter(parameter);
        if (current == value || !_onGrid(value, minimum, maximum, step)) revert InvalidValue();
        bytes32 fingerprint = keccak256(abi.encode(vault, parameter, value));
        if (block.timestamp < rejectedUntil[fingerprint]) revert TooEarly(rejectedUntil[fingerprint]);
        _advanceQueue(vault);
        uint256 active = pendingProposal[vault];
        uint256 waiting = queuedAuthor[vault][msg.sender];
        if (waiting != 0) revert PendingProposal(waiting);
        if (queuedSetting[vault][parameter] != 0) revert PendingProposal(queuedSetting[vault][parameter]);
        if (active != 0) {
            Proposal storage ballot = _proposals[active];
            if (ballot.proposer == msg.sender || (ballot.parameter == parameter && ballot.value == value)) {
                revert PendingProposal(active);
            }
        }

        id = ++proposalCount;
        Proposal storage proposal = _proposals[id];
        proposal.pool = vault;
        proposal.proposer = msg.sender;
        proposal.modelId = pool.modelId;
        proposal.contentHash = contentHash;
        proposal.parameter = parameter;
        proposal.value = value;
        if (active == 0) {
            _open(id);
        } else {
            proposal.outcome = Outcome.Queued;
            queuedSetting[vault][parameter] = id;
            queuedAuthor[vault][msg.sender] = id;
            emit ProposalQueued(id, vault, msg.sender, parameter);
        }
    }

    function _open(uint256 id) private {
        Proposal storage proposal = _proposals[id];
        address vault = proposal.pool;
        Pool storage pool = pools[vault];
        uint64 startsAt = uint64(block.timestamp) + OPEN_DELAY;
        uint64 endsAt = startsAt + VOTING_PERIOD;
        uint64 snapshot = ++clock;
        uint64 electorate = pool.matureWallets;
        proposal.outcome = Outcome.Pending;
        proposal.engineRevision = IDepositorParameterTarget(pool.engine).depositorConfigurationRevision();
        if (pool.hedge != address(0)) {
            proposal.hedgeRevision = IDepositorParameterTarget(pool.hedge).depositorConfigurationRevision();
        }
        proposal.snapshot = snapshot;
        proposal.referenceTime = uint64(block.timestamp);
        proposal.startsAt = startsAt;
        proposal.endsAt = endsAt;
        proposal.executableAt = endsAt + NOTICE;
        proposal.expiresAt = endsAt + NOTICE + EXECUTION_WINDOW;
        proposal.electorate = electorate;
        pendingProposal[vault] = id;
        emit ProposalCreated(
            id, vault, proposal.proposer, proposal.parameter, proposal.value, snapshot, electorate, startsAt, endsAt, proposal.contentHash
        );
    }

    function vote(uint256 id, Choice choice) external nonReentrant {
        Proposal storage proposal = _proposals[id];
        if (
            proposal.pool == address(0) || proposal.outcome != Outcome.Pending || block.timestamp < proposal.startsAt
                || block.timestamp >= proposal.endsAt
        ) revert NotVoting();
        if (hasVoted[id][msg.sender]) revert AlreadyVoted();
        if (!eligibleAt(id, msg.sender) || holdings[proposal.pool][msg.sender].balance == 0) revert NotEligible();
        hasVoted[id][msg.sender] = true;
        if (choice == Choice.For) ++proposal.forVotes;
        else if (choice == Choice.Against) ++proposal.againstVotes;
        else ++proposal.abstentions;
        emit VoteCast(id, msg.sender, choice);
    }

    function eligibleAt(uint256 id, address wallet) public view returns (bool) {
        Proposal storage proposal = _proposals[id];
        if (proposal.pool == address(0)) return false;
        Checkpoint memory point = _at(_history[proposal.pool][wallet], proposal.snapshot);
        return point.balance != 0 && uint256(point.positiveSince) + MATURITY <= proposal.referenceTime;
    }

    function historicalShares(address vault, address wallet, uint64 point)
        external
        view
        returns (uint256 balance, uint64 positiveSince)
    {
        Checkpoint memory checkpoint = _at(_history[vault][wallet], point);
        return (checkpoint.balance, checkpoint.positiveSince);
    }

    function getProposal(uint256 id) external view returns (Proposal memory) {
        return _proposals[id];
    }

    function parameterBounds(address vault, uint8 parameter)
        external
        view
        returns (
            uint32 current,
            uint32 minimum,
            uint32 maximum,
            uint32 step,
            uint256 engineRevision,
            uint256 hedgeRevision
        )
    {
        Pool storage pool = pools[vault];
        if (pool.engine == address(0)) revert InvalidPool();
        if (parameter > 4 || (parameter == 4 && pool.hedge == address(0))) revert InvalidParameter();
        (current, minimum, maximum, step) =
            IDepositorParameterTarget(parameter == 4 ? pool.hedge : pool.engine).depositorParameter(parameter);
        engineRevision = IDepositorParameterTarget(pool.engine).depositorConfigurationRevision();
        if (pool.hedge != address(0)) {
            hedgeRevision = IDepositorParameterTarget(pool.hedge).depositorConfigurationRevision();
        }
    }

    function quorum(uint256 electorate) public pure returns (uint256 required) {
        required = (electorate * 30 + 99) / 100;
        if (required < MIN_VOTERS) required = MIN_VOTERS;
    }

    /// @notice Per-pool, per-setting cooldown. Zero dates mean no prior successful application.
    function parameterCooldown(address vault, uint8 parameter)
        public
        view
        returns (uint64 lastExecutedAt, uint64 nextProposalAt, uint64 nextExecutionAt)
    {
        Pool storage pool = pools[vault];
        if (pool.engine == address(0)) revert InvalidPool();
        if (parameter > 4 || (parameter == 4 && pool.hedge == address(0))) revert InvalidParameter();
        lastExecutedAt = lastParameterExecution[vault][parameter];
        if (lastExecutedAt != 0) {
            nextProposalAt = lastExecutedAt + PARAMETER_PROPOSAL_DELAY;
            nextExecutionAt = lastExecutedAt + PARAMETER_CHANGE_DELAY;
        }
        if (_retrySettingAfter[vault][parameter] > nextProposalAt) nextProposalAt = _retrySettingAfter[vault][parameter];
    }

    function finalize(uint256 id) external nonReentrant returns (Outcome) {
        Proposal storage proposal = _proposals[id];
        _finalize(id, proposal);
        return proposal.outcome;
    }

    function release(address vault) external nonReentrant returns (bool progressed) {
        uint256 before = pendingProposal[vault];
        Outcome previous = _proposals[before].outcome;
        _release(vault);
        if (_advanceQueue(vault)) return true;
        return pendingProposal[vault] != before || _proposals[before].outcome != previous;
    }

    function nextQueuedProposal(address vault) public view returns (uint256 next) {
        if (pendingProposal[vault] != 0) return 0;
        Pool storage pool = pools[vault];
        if (pool.queueCursor < _maturities[vault].length
            && _maturities[vault][pool.queueCursor].dueAt <= block.timestamp) return 0;
        for (uint8 parameter; parameter < 5; ++parameter) {
            uint256 id = queuedSetting[vault][parameter];
            if (id == 0 || (next != 0 && id >= next)) continue;
            Proposal storage p = _proposals[id];
            (, uint64 available,) = parameterCooldown(vault, parameter);
            if (block.timestamp >= available &&
                block.timestamp >= rejectedUntil[keccak256(abi.encode(vault, parameter, p.value))]) next = id;
        }
    }

    function proposalQueue(address vault) external view returns (uint256[5] memory waiting, uint256 ready) {
        for (uint8 i; i < waiting.length; ++i) waiting[i] = queuedSetting[vault][i];
        ready = nextQueuedProposal(vault);
    }

    function _advanceQueue(address vault) private returns (bool) {
        uint256 next = nextQueuedProposal(vault);
        if (next == 0) return false;
        // A queued request may have lost its electorate since submission.
        // Discarding it also counts as progress for a keeper calling release().
        if (pools[vault].matureWallets < MIN_VOTERS) {
            _discardQueued(next);
        } else {
            _unlinkQueued(_proposals[next]);
            _open(next);
        }
        return true;
    }

    function _unlinkQueued(Proposal storage p) private {
        delete queuedAuthor[p.pool][p.proposer];
        delete queuedSetting[p.pool][p.parameter];
    }

    function _discardQueued(uint256 id) private {
        Proposal storage p = _proposals[id];
        _unlinkQueued(p);
        p.outcome = Outcome.Invalidated;
        emit ProposalFinalized(id, Outcome.Invalidated);
    }

    function withdrawQueued(uint256 id) external nonReentrant {
        Proposal storage p = _proposals[id];
        if (p.outcome != Outcome.Queued || p.proposer != msg.sender) revert Unauthorized();
        _discardQueued(id);
    }

    function invalidate(uint256 id) external nonReentrant {
        Proposal storage proposal = _proposals[id];
        if (
            proposal.pool == address(0) || (proposal.outcome != Outcome.Pending && proposal.outcome != Outcome.Accepted)
        ) {
            revert InvalidState();
        }
        if (!_stale(proposal)) revert InvalidState();
        proposal.outcome = Outcome.Invalidated;
        if (pendingProposal[proposal.pool] == id) delete pendingProposal[proposal.pool];
        emit ProposalFinalized(id, Outcome.Invalidated);
    }

    function execute(uint256 id) external nonReentrant {
        Proposal storage proposal = _proposals[id];
        if (proposal.outcome == Outcome.Pending) _finalize(id, proposal);
        if (proposal.outcome != Outcome.Accepted) revert InvalidState();
        if (block.timestamp < proposal.executableAt) revert TooEarly(proposal.executableAt);
        if (block.timestamp >= proposal.expiresAt) revert InvalidState();
        if (_stale(proposal)) revert StaleRevision();
        (,, uint64 nextExecutionAt) = parameterCooldown(proposal.pool, proposal.parameter);
        if (block.timestamp < nextExecutionAt) revert TooEarly(nextExecutionAt);
        if (_releaseIncompatibleHedge(id, proposal)) return;
        Pool storage pool = pools[proposal.pool];
        // Set state before calls; reversion rolls the complete operation back, including both DN targets.
        proposal.outcome = Outcome.Executed;
        delete pendingProposal[proposal.pool];
        lastParameterExecution[proposal.pool][proposal.parameter] = uint64(block.timestamp);
        if (proposal.parameter == 4) {
            IDepositorParameterTarget(pool.hedge).applyDepositorParameter(4, proposal.value, proposal.hedgeRevision);
            IDepositorStrategyTarget(pool.engine).invalidateDepositorDecision(proposal.engineRevision);
        } else {
            IDepositorParameterTarget(pool.engine)
                .applyDepositorParameter(proposal.parameter, proposal.value, proposal.engineRevision);
        }
        IDepositorStrategyTarget(pool.engine).checkpointMarketState();
        // All five settings can affect maintenance readiness. Use the same chain-local floor after the refresh.
        registry.requireHfDepositFloor(proposal.pool);
        uint256 queued = queuedSetting[proposal.pool][proposal.parameter];
        if (queued != 0 && _proposals[queued].value == proposal.value) _discardQueued(queued);
        emit ParameterExecuted(id, proposal.pool, proposal.parameter, proposal.value);
    }

    function _release(address vault) private {
        uint256 id = pendingProposal[vault];
        if (id == 0) return;
        Proposal storage proposal = _proposals[id];
        if (proposal.outcome == Outcome.Pending && block.timestamp >= proposal.endsAt) _finalize(id, proposal);
        if (proposal.outcome == Outcome.Accepted && block.timestamp >= proposal.expiresAt) {
            proposal.outcome = Outcome.Expired;
            emit ProposalFinalized(id, Outcome.Expired);
        } else if (proposal.outcome == Outcome.Accepted && block.timestamp >= proposal.executableAt) {
            if (_releaseIncompatibleHedge(id, proposal)) return;
        }
        if (proposal.outcome != Outcome.Pending && proposal.outcome != Outcome.Accepted) delete pendingProposal[vault];
    }

    function _releaseIncompatibleHedge(uint256 id, Proposal storage proposal) private returns (bool) {
        if (proposal.parameter != 4) return false;
        // Only an explicit ABI false from the registered hedge is evidence. A missing
        // reader, failed call or malformed answer leaves the ordinary guarded execution available.
        (bool ok, bytes memory answer) = pools[proposal.pool].hedge.staticcall(
            abi.encodeCall(IDepositorHedgeTarget.depositorHfTargetCompatible, (proposal.value))
        );
        if (!ok || answer.length != 32 || abi.decode(answer, (uint256)) != 0) return false;
        proposal.outcome = Outcome.Invalidated;
        delete pendingProposal[proposal.pool];
        emit ProposalFinalized(id, Outcome.Invalidated);
        return true;
    }

    function _finalize(uint256 id, Proposal storage proposal) private {
        if (proposal.pool == address(0) || proposal.outcome != Outcome.Pending) revert InvalidState();
        if (block.timestamp < proposal.endsAt) revert TooEarly(proposal.endsAt);
        uint256 participation = uint256(proposal.forVotes) + proposal.againstVotes;
        if (participation < quorum(proposal.electorate)) proposal.outcome = Outcome.NoQuorum;
        else if (proposal.forVotes == proposal.againstVotes) proposal.outcome = Outcome.Tie;
        else if (proposal.forVotes > proposal.againstVotes) proposal.outcome = Outcome.Accepted;
        else proposal.outcome = Outcome.Rejected;
        if (proposal.outcome == Outcome.Tie || proposal.outcome == Outcome.NoQuorum) {
            _retrySettingAfter[proposal.pool][proposal.parameter] = proposal.endsAt + REPROPOSAL_DELAY;
        }
        if (proposal.outcome == Outcome.Rejected) {
            rejectedUntil[keccak256(abi.encode(proposal.pool, proposal.parameter, proposal.value))] =
                proposal.endsAt + REPROPOSAL_DELAY;
        }
        if (proposal.outcome != Outcome.Accepted) delete pendingProposal[proposal.pool];
        emit ProposalFinalized(id, proposal.outcome);
    }

    function _stale(Proposal storage proposal) private view returns (bool) {
        Pool storage pool = pools[proposal.pool];
        return pool.modelId != proposal.modelId || pool.investedWallets == 0
            || IDepositorParameterTarget(pool.engine).depositorConfigurationRevision() != proposal.engineRevision
            || (pool.hedge != address(0)
                && IDepositorParameterTarget(pool.hedge).depositorConfigurationRevision() != proposal.hedgeRevision);
    }

    function _at(Checkpoint[] storage history, uint64 point) private view returns (Checkpoint memory) {
        uint256 low;
        uint256 high = history.length;
        while (low < high) {
            uint256 mid = (low + high) / 2;
            if (history[mid].clock <= point) low = mid + 1;
            else high = mid;
        }
        return low == 0 ? Checkpoint(0, 0, 0) : history[low - 1];
    }

    function _onGrid(uint32 value, uint32 minimum, uint32 maximum, uint32 step) private pure returns (bool) {
        return step != 0 && maximum > minimum && (maximum - minimum) % step == 0 && minimum <= value && value <= maximum && (value - minimum) % step == 0;
    }
}
