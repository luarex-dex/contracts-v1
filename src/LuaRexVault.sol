// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

/// @title LuaRexVault
/// @notice Central vault for all user balances across all markets
/// @dev Markets lock/unlock funds, vault handles settlement
contract LuaRexVault is ReentrancyGuard, Ownable2Step, Pausable {
    using SafeERC20 for IERC20;

    // ============ State Variables ============

    /// @notice User balances per token (total = available + locked)
    mapping(address token => mapping(address user => uint256)) public balances;

    /// @notice Locked balances per market per token per user
    mapping(address market => mapping(address token => mapping(address user => uint256))) public locked;

    /// @notice Total locked per token per user (cached for efficiency)
    mapping(address token => mapping(address user => uint256)) public totalLocked;

    /// @notice Authorized markets that can lock/unlock/settle
    mapping(address => bool) public authorizedMarkets;

    /// @notice Collected fees per token
    mapping(address token => uint256) public collectedFees;

    /// @notice Total deposited balance per token (for rescue calculation)
    mapping(address token => uint256) public totalDeposited;

    /// @notice Trusted router for depositFor
    address public trustedRouter;

    /// @notice Allowed tokens (if enabled)
    mapping(address token => bool) public allowedTokens;

    /// @notice Whether token allowlist is enabled (default: true for safety)
    bool public tokenAllowlistEnabled = true;

    /// @notice One-way lockdown mode — irreversible emergency state
    bool public lockdownMode;

    // ============ Events ============

    event Deposit(address indexed user, address indexed token, uint256 amount);
    event Withdraw(address indexed user, address indexed token, uint256 amount);
    event Locked(address indexed market, address indexed user, address indexed token, uint256 amount);
    event Unlocked(address indexed market, address indexed user, address indexed token, uint256 amount);
    event TradeSettled(
        address indexed market,
        address indexed maker,
        address indexed taker,
        address makerToken,
        address takerToken,
        uint256 makerAmount,
        uint256 takerAmount
    );
    event MarketAuthorized(address indexed market);
    event MarketDeauthorized(address indexed market);
    event TrustedRouterUpdated(address indexed router);
    event FeesWithdrawn(address indexed token, address indexed to, uint256 amount);
    event EmergencyUnlock(address indexed market, address indexed user, address indexed token, uint256 amount);
    event TokenAllowlistUpdated(bool enabled);
    event TokenAllowed(address indexed token);
    event TokenDisallowed(address indexed token);
    event TokensRescued(address indexed token, address indexed to, uint256 amount);
    event LockdownEntered();
    event ForceWithdraw(address indexed user, address indexed token, uint256 amount);
    event ForceWithdrawFailed(address indexed user, address indexed token, uint256 amount);

    // ============ Errors ============

    error InsufficientBalance();
    error InsufficientLockedBalance();
    error InvalidAmount();
    error ZeroAddress();
    error NotAuthorizedMarket();
    error NotTrustedRouter();
    error MarketAlreadyAuthorized();
    error MarketNotAuthorized();
    error InvalidSettlement();
    error NothingToUnlock();
    error TokenNotAllowed();
    error NoTokensToRescue();
    error ArrayLengthMismatch();
    error MakerRebateExceedsTakerFee();
    error NotInLockdown();
    error AlreadyInLockdown();
    error FeesExceedAmount();
    error FeeOnTransferNotSupported();

    // ============ Modifiers ============

    modifier onlyAuthorizedMarket() {
        if (!authorizedMarkets[msg.sender]) revert NotAuthorizedMarket();
        _;
    }

    modifier onlyTrustedRouter() {
        if (msg.sender != trustedRouter) revert NotTrustedRouter();
        _;
    }

    // ============ Constructor ============

    constructor() Ownable(msg.sender) {}

    // ============ User Functions ============

    /// @notice Deposit tokens into the vault
    /// @param token The token to deposit
    /// @param amount The amount to deposit
    function deposit(address token, uint256 amount) external nonReentrant whenNotPaused {
        if (token == address(0)) revert ZeroAddress();
        if (amount == 0) revert InvalidAmount();
        if (tokenAllowlistEnabled && !allowedTokens[token]) revert TokenNotAllowed();

        // Disallow fee-on-transfer / deflationary tokens: the vault's accounting
        // assumes 1:1 correspondence between transfer amounts and balance credits.
        uint256 balanceBefore = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        if (IERC20(token).balanceOf(address(this)) - balanceBefore != amount) revert FeeOnTransferNotSupported();

        balances[token][msg.sender] += amount;
        totalDeposited[token] += amount;

        emit Deposit(msg.sender, token, amount);
    }

    /// @notice Deposit tokens on behalf of a user (router only)
    /// @param token The token to deposit
    /// @param amount The amount to deposit
    /// @param user The user to credit
    function depositFor(address token, uint256 amount, address user)
        external
        nonReentrant
        whenNotPaused
        onlyTrustedRouter
    {
        if (token == address(0)) revert ZeroAddress();
        if (amount == 0) revert InvalidAmount();
        if (user == address(0)) revert ZeroAddress();
        if (tokenAllowlistEnabled && !allowedTokens[token]) revert TokenNotAllowed();

        // Disallow fee-on-transfer / deflationary tokens: the vault's accounting
        // assumes 1:1 correspondence between transfer amounts and balance credits.
        uint256 balanceBefore = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        if (IERC20(token).balanceOf(address(this)) - balanceBefore != amount) revert FeeOnTransferNotSupported();

        balances[token][user] += amount;
        totalDeposited[token] += amount;

        emit Deposit(user, token, amount);
    }

    /// @notice Withdraw tokens from the vault
    /// @param token The token to withdraw
    /// @param amount The amount to withdraw
    function withdraw(address token, uint256 amount) external nonReentrant {
        if (amount == 0) revert InvalidAmount();

        uint256 available = getAvailableBalance(msg.sender, token);
        if (available < amount) revert InsufficientBalance();

        balances[token][msg.sender] -= amount;
        totalDeposited[token] -= amount;
        IERC20(token).safeTransfer(msg.sender, amount);

        emit Withdraw(msg.sender, token, amount);
    }

    /// @notice Withdraw tokens on behalf of a user (router only)
    /// @param token The token to withdraw
    /// @param amount The amount to withdraw
    /// @param user The user to debit
    /// @param recipient The address to send tokens to
    function withdrawFor(address token, uint256 amount, address user, address recipient)
        external
        nonReentrant
        onlyTrustedRouter
    {
        if (amount == 0) revert InvalidAmount();
        if (recipient == address(0)) revert ZeroAddress();

        uint256 available = getAvailableBalance(user, token);
        if (available < amount) revert InsufficientBalance();

        balances[token][user] -= amount;
        totalDeposited[token] -= amount;
        IERC20(token).safeTransfer(recipient, amount);

        emit Withdraw(user, token, amount);
    }

    // ============ Market Functions ============

    /// @notice Lock user funds for an order (market only)
    /// @param user The user whose funds to lock
    /// @param token The token to lock
    /// @param amount The amount to lock
    function lock(address user, address token, uint256 amount) external onlyAuthorizedMarket whenNotPaused {
        if (amount == 0) revert InvalidAmount();

        uint256 available = getAvailableBalance(user, token);
        if (available < amount) revert InsufficientBalance();

        locked[msg.sender][token][user] += amount;
        totalLocked[token][user] += amount;

        emit Locked(msg.sender, user, token, amount);
    }

    /// @notice Unlock user funds from an order (market only)
    /// @param user The user whose funds to unlock
    /// @param token The token to unlock
    /// @param amount The amount to unlock
    function unlock(address user, address token, uint256 amount) external onlyAuthorizedMarket {
        if (amount == 0) revert InvalidAmount();

        uint256 lockedAmount = locked[msg.sender][token][user];
        if (lockedAmount < amount) revert InsufficientLockedBalance();

        locked[msg.sender][token][user] -= amount;
        totalLocked[token][user] -= amount;

        emit Unlocked(msg.sender, user, token, amount);
    }

    /// @notice Settle a trade between maker and taker (market only)
    /// @param maker The maker (has locked funds)
    /// @param taker The taker (uses available balance)
    /// @param makerGivesToken Token the maker is selling
    /// @param takerGivesToken Token the taker is paying
    /// @param makerGivesAmount Amount maker sends
    /// @param takerGivesAmount Amount taker sends (before fees)
    /// @param makerFee Fee charged to maker (can be negative for rebate)
    /// @param takerFee Fee charged to taker
    function settleTrade(
        address maker,
        address taker,
        address makerGivesToken,
        address takerGivesToken,
        uint256 makerGivesAmount,
        uint256 takerGivesAmount,
        int256 makerFee,
        uint256 takerFee
    ) external onlyAuthorizedMarket whenNotPaused {
        // Validate settlement parameters
        if (makerGivesToken == address(0) || takerGivesToken == address(0)) revert ZeroAddress();
        if (makerGivesToken == takerGivesToken) revert InvalidSettlement();
        if (makerGivesAmount == 0 || takerGivesAmount == 0) revert InvalidAmount();

        // 1. Unlock and debit maker's tokens
        uint256 makerLocked = locked[msg.sender][makerGivesToken][maker];
        if (makerLocked < makerGivesAmount) revert InsufficientLockedBalance();

        locked[msg.sender][makerGivesToken][maker] -= makerGivesAmount;
        totalLocked[makerGivesToken][maker] -= makerGivesAmount;
        balances[makerGivesToken][maker] -= makerGivesAmount;

        // 2. Calculate fee distribution
        uint256 takerReceives;
        uint256 makerRebateAmount;
        uint256 protocolFee;

        if (makerFee >= 0) {
            // Positive maker fee: both fees deducted from taker's received amount
            uint256 totalFee = takerFee + uint256(makerFee);
            if (totalFee > makerGivesAmount) revert FeesExceedAmount();
            takerReceives = makerGivesAmount - totalFee;
            protocolFee = totalFee;
        } else {
            // Negative maker fee: actual rebate to maker in makerGivesToken
            // Funded from the taker fee (NegativeNetFee constraint ensures takerFee >= abs(makerFee))
            makerRebateAmount = uint256(-makerFee);
            if (makerRebateAmount > takerFee) revert MakerRebateExceedsTakerFee();
            if (takerFee > makerGivesAmount) revert FeesExceedAmount();
            takerReceives = makerGivesAmount - takerFee;
            protocolFee = takerFee - makerRebateAmount;
        }

        // 3. Credit taker with maker's tokens minus taker fee
        balances[makerGivesToken][taker] += takerReceives;

        // 4. Credit maker rebate in makerGivesToken (if any)
        if (makerRebateAmount > 0) {
            balances[makerGivesToken][maker] += makerRebateAmount;
        }

        // 5. Debit taker's tokens (must have available balance)
        uint256 takerAvailable = getAvailableBalance(taker, takerGivesToken);
        if (takerAvailable < takerGivesAmount) revert InsufficientBalance();
        balances[takerGivesToken][taker] -= takerGivesAmount;

        // 6. Credit maker with full taker amount
        balances[takerGivesToken][maker] += takerGivesAmount;

        // 7. Collect protocol fees in makerGivesToken
        if (protocolFee > 0) {
            collectedFees[makerGivesToken] += protocolFee;
            // Reduce totalDeposited to keep accounting accurate:
            // fees are taken from user balances, so totalDeposited must reflect
            // only user-owned funds, not protocol fees
            totalDeposited[makerGivesToken] -= protocolFee;
        }

        emit TradeSettled(
            msg.sender, maker, taker, makerGivesToken, takerGivesToken, makerGivesAmount, takerGivesAmount
        );
    }

    // ============ View Functions ============

    /// @notice Get user's total balance (available + locked)
    function getBalance(address user, address token) external view returns (uint256) {
        return balances[token][user];
    }

    /// @notice Get user's available balance (total - locked)
    function getAvailableBalance(address user, address token) public view returns (uint256) {
        return balances[token][user] - totalLocked[token][user];
    }

    /// @notice Get user's locked balance in a specific market
    function getLockedBalance(address market, address user, address token) external view returns (uint256) {
        return locked[market][token][user];
    }

    /// @notice Get user's total locked balance across all markets
    function getTotalLockedBalance(address user, address token) external view returns (uint256) {
        return totalLocked[token][user];
    }

    // ============ Admin Functions ============

    /// @notice Authorize a market to lock/unlock/settle
    function authorizeMarket(address market) external onlyOwner {
        if (market == address(0)) revert ZeroAddress();
        if (authorizedMarkets[market]) revert MarketAlreadyAuthorized();

        authorizedMarkets[market] = true;
        emit MarketAuthorized(market);
    }

    /// @notice Deauthorize a market
    function deauthorizeMarket(address market) external onlyOwner {
        if (!authorizedMarkets[market]) revert MarketNotAuthorized();

        authorizedMarkets[market] = false;
        emit MarketDeauthorized(market);
    }

    /// @notice Set trusted router
    function setTrustedRouter(address router) external onlyOwner {
        if (router == address(0)) revert ZeroAddress();
        trustedRouter = router;
        emit TrustedRouterUpdated(router);
    }

    /// @notice Withdraw collected fees to a specified recipient
    /// @param token The token to withdraw fees for
    /// @param to The address to send fees to
    function withdrawFees(address token, address to) external onlyOwner nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        uint256 amount = collectedFees[token];
        if (amount == 0) revert InvalidAmount();

        collectedFees[token] = 0;
        IERC20(token).safeTransfer(to, amount);

        emit FeesWithdrawn(token, to, amount);
    }

    /// @notice Pause the vault
    function pause() external onlyOwner {
        _pause();
    }

    /// @notice Unpause the vault (blocked in lockdown mode)
    function unpause() external onlyOwner {
        if (lockdownMode) revert AlreadyInLockdown();
        _unpause();
    }

    /// @notice Emergency unlock funds from a deauthorized market
    /// @dev Only callable by owner, only for deauthorized markets
    /// @param market The deauthorized market
    /// @param user The user whose funds to unlock
    /// @param token The token to unlock
    function emergencyUnlock(address market, address user, address token) external onlyOwner {
        if (lockdownMode) revert AlreadyInLockdown();
        // Can only emergency unlock from deauthorized markets
        if (authorizedMarkets[market]) revert MarketAlreadyAuthorized();

        uint256 lockedAmount = locked[market][token][user];
        if (lockedAmount == 0) revert NothingToUnlock();

        locked[market][token][user] = 0;
        totalLocked[token][user] -= lockedAmount;

        emit EmergencyUnlock(market, user, token, lockedAmount);
    }

    /// @notice Emergency unlock funds for multiple users from a deauthorized market
    /// @param market The deauthorized market
    /// @param users Array of users whose funds to unlock
    /// @param tokens Array of tokens to unlock (parallel with users)
    function emergencyUnlockBatch(address market, address[] calldata users, address[] calldata tokens)
        external
        onlyOwner
    {
        if (lockdownMode) revert AlreadyInLockdown();
        if (authorizedMarkets[market]) revert MarketAlreadyAuthorized();
        if (users.length != tokens.length) revert ArrayLengthMismatch();

        for (uint256 i = 0; i < users.length; i++) {
            uint256 lockedAmount = locked[market][tokens[i]][users[i]];
            if (lockedAmount == 0) continue;

            locked[market][tokens[i]][users[i]] = 0;
            totalLocked[tokens[i]][users[i]] -= lockedAmount;

            emit EmergencyUnlock(market, users[i], tokens[i], lockedAmount);
        }
    }

    /// @notice Enable or disable token allowlist
    /// @param enabled Whether to enable the allowlist
    function setTokenAllowlistEnabled(bool enabled) external onlyOwner {
        tokenAllowlistEnabled = enabled;
        emit TokenAllowlistUpdated(enabled);
    }

    /// @notice Add a token to the allowlist
    /// @param token The token to allow
    function allowToken(address token) external onlyOwner {
        if (token == address(0)) revert ZeroAddress();
        allowedTokens[token] = true;
        emit TokenAllowed(token);
    }

    /// @notice Remove a token from the allowlist
    /// @param token The token to disallow
    function disallowToken(address token) external onlyOwner {
        allowedTokens[token] = false;
        emit TokenDisallowed(token);
    }

    /// @notice Batch allow multiple tokens
    /// @param tokens Array of tokens to allow
    function allowTokensBatch(address[] calldata tokens) external onlyOwner {
        for (uint256 i = 0; i < tokens.length; i++) {
            if (tokens[i] == address(0)) revert ZeroAddress();
            allowedTokens[tokens[i]] = true;
            emit TokenAllowed(tokens[i]);
        }
    }

    // ============ Lockdown Functions ============

    /// @notice Enter irreversible lockdown mode — pauses vault permanently
    /// @dev Once entered, only forceWithdraw and user withdraw are allowed
    function enterLockdown() external onlyOwner {
        if (lockdownMode) revert AlreadyInLockdown();
        lockdownMode = true;
        _pause();
        emit LockdownEntered();
    }

    /// @notice Force-withdraw a user's full balance to their address
    /// @dev Per-market `locked` mappings are intentionally not zeroed here.
    ///      This is harmless since lockdown mode is irreversible — no market
    ///      operations can reference stale locked values after lockdown.
    /// @param token The token to withdraw
    /// @param user The user whose funds to return
    function forceWithdraw(address token, address user) external onlyOwner nonReentrant {
        if (!lockdownMode) revert NotInLockdown();

        uint256 balance = balances[token][user];
        if (balance == 0) return;

        balances[token][user] = 0;
        totalLocked[token][user] = 0;
        totalDeposited[token] -= balance;

        IERC20(token).safeTransfer(user, balance);
        emit ForceWithdraw(user, token, balance);
    }

    /// @notice Force-withdraw multiple users' balances in a single token
    /// @dev Uses try/catch so one blacklisted user doesn't block the batch
    /// @param token The token to withdraw
    /// @param users Array of users whose funds to return
    function forceWithdrawBatch(address token, address[] calldata users) external onlyOwner nonReentrant {
        if (!lockdownMode) revert NotInLockdown();

        for (uint256 i = 0; i < users.length; i++) {
            address user = users[i];
            uint256 balance = balances[token][user];
            if (balance == 0) continue;

            uint256 lockedAmount = totalLocked[token][user];
            balances[token][user] = 0;
            totalLocked[token][user] = 0;
            totalDeposited[token] -= balance;

            // Use low-level call to handle non-standard tokens (e.g. USDT returns void)
            // Success if call didn't revert and either: returned nothing/short data, or returned true
            (bool callSuccess, bytes memory data) =
                token.call(abi.encodeWithSelector(IERC20.transfer.selector, user, balance));
            if (callSuccess && (data.length < 32 || abi.decode(data, (bool)))) {
                emit ForceWithdraw(user, token, balance);
            } else {
                // Re-credit on failed transfer (e.g. blacklisted user)
                balances[token][user] = balance;
                totalLocked[token][user] = lockedAmount;
                totalDeposited[token] += balance;
                emit ForceWithdrawFailed(user, token, balance);
            }
        }
    }

    /// @notice Rescue tokens accidentally sent directly to this contract
    /// @dev Can only rescue tokens that exceed the accounted balance (user deposits + fees)
    /// @param token The token to rescue
    /// @param to The address to send rescued tokens to
    function rescueTokens(address token, address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();

        // Get the actual token balance of the contract
        uint256 actualBalance = IERC20(token).balanceOf(address(this));

        // Accounted balance = user deposits + collected fees
        uint256 accountedBalance = totalDeposited[token] + collectedFees[token];

        if (actualBalance <= accountedBalance) revert NoTokensToRescue();

        uint256 rescuableAmount = actualBalance - accountedBalance;
        IERC20(token).safeTransfer(to, rescuableAmount);

        emit TokensRescued(token, to, rescuableAmount);
    }
}
