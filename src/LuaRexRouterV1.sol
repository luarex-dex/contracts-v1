// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";

interface ILuaRexVault {
    function deposit(address token, uint256 amount) external;
    function depositFor(address token, uint256 amount, address user) external;
    function withdraw(address token, uint256 amount) external;
    function withdrawFor(address token, uint256 amount, address user, address recipient) external;
    function getAvailableBalance(address user, address token) external view returns (uint256);
}

interface IOrderbook {
    enum Side {
        Buy,
        Sell
    }
    enum OrderType {
        GTC,
        FOK,
        IOC,
        PostOnly
    }

    struct OrderParams {
        Side side;
        uint256 price;
        uint256 amount;
    }

    struct EditParams {
        uint256 orderId;
        uint256 newPrice;
        uint256 newAmount;
    }

    function createOrderFor(address user, Side side, uint256 price, uint256 amount, OrderType orderType)
        external
        returns (uint256);
    function marketBuyFor(address user, uint256 maxQuoteSpend) external returns (uint256, uint256);
    function createOrderBatchFor(address user, OrderParams[] calldata orderParams) external returns (uint256[] memory);
    function editOrderFor(address user, uint256 orderId, uint256 newPrice, uint256 newAmount) external;
    function editOrderBatchFor(address user, EditParams[] calldata edits) external;
    function cancelOrderFor(address user, uint256 orderId) external;
    function cancelOrderBatchFor(address user, uint256[] calldata orderIds) external;

    function baseToken() external view returns (IERC20);
    function quoteToken() external view returns (IERC20);
    function getBestBid() external view returns (uint256);
    function getBestAsk() external view returns (uint256);
}

interface IOrderbookFactory {
    function getMarketByPair(address baseToken, address quoteToken) external view returns (address);
    function isMarket(address market) external view returns (bool);
}

interface IWETH {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

/// @title LuaRexRouterV1
/// @notice Router contract for simplified interaction with the Orderbook DEX
/// @dev Provides single-transaction operations and ETH wrapping
contract LuaRexRouterV1 is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ State Variables ============

    ILuaRexVault public immutable vault;
    IWETH public immutable weth;
    IOrderbookFactory public immutable factory;

    uint256 private constant PRICE_PRECISION = 1e18;

    // ============ Errors ============

    error Expired();
    error InvalidValue();
    error InvalidAmount();
    error InsufficientETH();
    error ETHTransferFailed();
    error OnlyWETH();
    error NoETHToRescue();
    error ZeroAddress();
    error InsufficientOutput();
    error MarketNotFound();
    error MulticallFailed();
    // ============ Events ============

    event DepositETH(address indexed user, address indexed orderbook, uint256 amount);
    event WithdrawETH(address indexed user, uint256 amount);
    event TokensRescued(address indexed token, address indexed to, uint256 amount);
    event ETHRescued(address indexed to, uint256 amount);
    event Swap(
        address indexed user, address indexed orderbook, IOrderbook.Side side, uint256 amountIn, uint256 amountOut
    );
    // ============ Modifiers ============

    modifier ensure(uint256 deadline) {
        if (block.timestamp > deadline) revert Expired();
        _;
    }

    modifier onlyValidMarket(IOrderbook orderbook) {
        if (!factory.isMarket(address(orderbook))) revert MarketNotFound();
        _;
    }

    // ============ Constructor ============

    /// @param _vault Address of the LuaRexVault contract
    /// @param _weth Address of the WETH contract
    /// @param _factory Address of the OrderbookFactory contract
    constructor(address _vault, address _weth, address _factory) Ownable(msg.sender) {
        if (_vault == address(0) || _weth == address(0) || _factory == address(0)) {
            revert ZeroAddress();
        }
        vault = ILuaRexVault(_vault);
        weth = IWETH(_weth);
        factory = IOrderbookFactory(_factory);
    }

    // ============ Deposit Functions ============

    /// @notice Deposit tokens into the vault
    /// @param token The token to deposit
    /// @param amount The amount to deposit
    /// @param deadline Transaction deadline timestamp
    function deposit(address token, uint256 amount, uint256 deadline) external nonReentrant ensure(deadline) {
        if (amount == 0) revert InvalidAmount();

        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        IERC20(token).forceApprove(address(vault), amount);
        vault.depositFor(token, amount, msg.sender);
    }

    /// @notice Deposit ETH (automatically wraps to WETH)
    /// @param deadline Transaction deadline timestamp
    function depositETH(uint256 deadline) external payable nonReentrant ensure(deadline) {
        if (msg.value == 0) revert InvalidValue();

        weth.deposit{value: msg.value}();
        IERC20(address(weth)).forceApprove(address(vault), msg.value);
        vault.depositFor(address(weth), msg.value, msg.sender);

        emit DepositETH(msg.sender, address(vault), msg.value);
    }

    // ============ Order Functions ============

    /// @notice Create a limit order on an orderbook
    /// @param orderbook The orderbook to create the order on
    /// @param side Order side (Buy or Sell)
    /// @param price Order price
    /// @param amount Order amount in base tokens
    /// @param orderType Type of order (GTC, FOK, IOC, PostOnly)
    /// @param deadline Transaction deadline
    /// @return orderId The ID of the created order
    function createOrder(
        IOrderbook orderbook,
        IOrderbook.Side side,
        uint256 price,
        uint256 amount,
        IOrderbook.OrderType orderType,
        uint256 deadline
    ) external nonReentrant ensure(deadline) onlyValidMarket(orderbook) returns (uint256 orderId) {
        orderId = orderbook.createOrderFor(msg.sender, side, price, amount, orderType);
    }

    /// @notice Create multiple orders in a single transaction
    /// @param orderbook The orderbook to create orders on
    /// @param orderParams Array of order parameters
    /// @param deadline Transaction deadline
    /// @return orderIds Array of created order IDs
    function createOrderBatch(IOrderbook orderbook, IOrderbook.OrderParams[] calldata orderParams, uint256 deadline)
        external
        nonReentrant
        ensure(deadline)
        onlyValidMarket(orderbook)
        returns (uint256[] memory orderIds)
    {
        orderIds = orderbook.createOrderBatchFor(msg.sender, orderParams);
    }

    /// @notice Edit an existing order
    /// @param orderbook The orderbook containing the order
    /// @param orderId The order to edit
    /// @param newPrice New price (0 to keep current)
    /// @param newAmount New amount (0 to keep current)
    /// @param deadline Transaction deadline
    function editOrder(IOrderbook orderbook, uint256 orderId, uint256 newPrice, uint256 newAmount, uint256 deadline)
        external
        nonReentrant
        ensure(deadline)
        onlyValidMarket(orderbook)
    {
        orderbook.editOrderFor(msg.sender, orderId, newPrice, newAmount);
    }

    /// @notice Edit multiple orders in a single transaction
    /// @param orderbook The orderbook containing the orders
    /// @param edits Array of edit parameters
    /// @param deadline Transaction deadline
    function editOrderBatch(IOrderbook orderbook, IOrderbook.EditParams[] calldata edits, uint256 deadline)
        external
        nonReentrant
        ensure(deadline)
        onlyValidMarket(orderbook)
    {
        orderbook.editOrderBatchFor(msg.sender, edits);
    }

    /// @notice Cancel an order
    /// @param orderbook The orderbook containing the order
    /// @param orderId The order to cancel
    function cancelOrder(IOrderbook orderbook, uint256 orderId) external nonReentrant onlyValidMarket(orderbook) {
        orderbook.cancelOrderFor(msg.sender, orderId);
    }

    /// @notice Cancel multiple orders in a single transaction
    /// @param orderbook The orderbook containing the orders
    /// @param orderIds Array of order IDs to cancel
    function cancelOrderBatch(IOrderbook orderbook, uint256[] calldata orderIds) external nonReentrant onlyValidMarket(orderbook) {
        orderbook.cancelOrderBatchFor(msg.sender, orderIds);
    }



    /// @notice Withdraw tokens from the vault
    /// @param token The token to withdraw
    /// @param amount The amount to withdraw
    /// @param deadline Transaction deadline
    function withdraw(address token, uint256 amount, uint256 deadline) external nonReentrant ensure(deadline) {
        vault.withdrawFor(token, amount, msg.sender, msg.sender);
    }

    // ============ Swap Functions ============

    /// @notice Swap exact input tokens for as many output tokens as possible
    /// @dev Looks up the orderbook from the factory by token pair and infers the side automatically.
    ///      Buy-side uses marketBuyFor with a quote budget cap to prevent overspending.
    ///      Sell-side uses IOC to fill what's available. Aggregator-friendly interface.
    /// @param tokenIn The token to sell
    /// @param tokenOut The token to receive
    /// @param amountIn Exact amount of input tokens to spend
    /// @param minAmountOut Minimum output tokens to receive (slippage protection)
    /// @param recipient Address to receive the output tokens
    /// @param deadline Transaction deadline
    /// @return amountOut The amount of output tokens received
    function swapExactInput(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        uint256 deadline
    ) external nonReentrant ensure(deadline) returns (uint256 amountOut) {
        if (amountIn == 0) revert InvalidAmount();
        if (recipient == address(0)) revert ZeroAddress();

        (IOrderbook orderbook, IOrderbook.Side side) = _resolveMarket(tokenIn, tokenOut);

        // Snapshot vault balances before
        uint256 inputBefore = vault.getAvailableBalance(msg.sender, tokenIn);
        uint256 outputBefore = vault.getAvailableBalance(msg.sender, tokenOut);

        // Pull input tokens and deposit to vault
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        IERC20(tokenIn).forceApprove(address(vault), amountIn);
        vault.depositFor(tokenIn, amountIn, msg.sender);

        // Execute IOC
        if (side == IOrderbook.Side.Buy) {
            // Buy: use marketBuyFor with quote budget = amountIn
            orderbook.marketBuyFor(msg.sender, amountIn);
        } else {
            // Sell: standard IOC, amount directly limits base spent
            orderbook.createOrderFor(msg.sender, side, 1, amountIn, IOrderbook.OrderType.IOC);
        }

        // Calculate output received
        uint256 outputAfter = vault.getAvailableBalance(msg.sender, tokenOut);
        amountOut = outputAfter - outputBefore;

        if (amountOut < minAmountOut) revert InsufficientOutput();

        // Withdraw output tokens to recipient
        if (amountOut > 0) {
            vault.withdrawFor(tokenOut, amountOut, msg.sender, recipient);
        }

        // Refund unspent input tokens to caller (not recipient)
        uint256 inputAfter = vault.getAvailableBalance(msg.sender, tokenIn);
        uint256 inputLeftover;
        if (inputAfter > inputBefore) {
            inputLeftover = inputAfter - inputBefore;
            if (inputLeftover > amountIn) inputLeftover = amountIn; // safety cap
            vault.withdrawFor(tokenIn, inputLeftover, msg.sender, msg.sender);
        }

        emit Swap(msg.sender, address(orderbook), side, amountIn - inputLeftover, amountOut);
    }

    // ============ Multicall ============

    /// @notice Execute multiple calls in a single transaction
    /// @dev Intentionally lacks nonReentrant. Each subcall has its own nonReentrant guard,
    ///      and delegatecall shares storage — so the reentrancy lock works transitively.
    ///      Adding nonReentrant here would break multicall, since subcalls would see the guard
    ///      already locked and revert. This follows the standard Uniswap V3 multicall pattern.
    ///
    ///      CRITICAL SECURITY NOTE: DO NOT ADD THE `payable` MODIFIER TO THIS FUNCTION!
    ///      Because this function uses `delegatecall`, `msg.value` persists across every
    ///      iteration of the loop. If this were payable, an attacker could call `depositETH()`
    ///      multiple times in a single multicall array, reusing the same `msg.value` to drain
    ///      ETH from the router's contract balance (the `msg.value` double-spend vulnerability).
    /// @param data Array of encoded function calls
    /// @return results Array of return data from each call
    function multicall(bytes[] calldata data) external returns (bytes[] memory results) {
        results = new bytes[](data.length);
        for (uint256 i = 0; i < data.length; i++) {
            (bool success, bytes memory result) = address(this).delegatecall(data[i]);
            if (!success) {
                // Bubble up the revert reason
                if (result.length > 0) {
                    assembly {
                        revert(add(result, 32), mload(result))
                    }
                }
                revert MulticallFailed();
            }
            results[i] = result;
        }
    }

    // ============ Withdraw ETH Functions ============

    /// @notice Withdraw WETH from vault and unwrap to ETH
    /// @param amount The amount of WETH to withdraw and unwrap
    /// @param deadline Transaction deadline timestamp
    function withdrawETH(uint256 amount, uint256 deadline) external nonReentrant ensure(deadline) {
        if (amount == 0) revert InvalidAmount();

        // Withdraw WETH from vault to this contract
        vault.withdrawFor(address(weth), amount, msg.sender, address(this));

        // Unwrap WETH to ETH
        weth.withdraw(amount);

        // Send ETH to user
        (bool success,) = msg.sender.call{value: amount}("");
        if (!success) revert ETHTransferFailed();

        emit WithdrawETH(msg.sender, amount);
    }

    // ============ Admin Functions ============

    /// @notice Rescue tokens accidentally sent to this contract
    /// @param token The token to rescue
    /// @param to The address to send tokens to
    /// @param amount The amount to rescue
    function rescueTokens(address token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        IERC20(token).safeTransfer(to, amount);
        emit TokensRescued(token, to, amount);
    }

    /// @notice Rescue ETH accidentally sent to this contract (not from WETH unwrap)
    /// @param to The address to send ETH to
    function rescueETH(address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        uint256 balance = address(this).balance;
        if (balance == 0) revert NoETHToRescue();
        (bool success,) = to.call{value: balance}("");
        if (!success) revert ETHTransferFailed();
        emit ETHRescued(to, balance);
    }

    // ============ Internal Functions ============

    /// @dev Resolves (tokenIn, tokenOut) to the orderbook and side.
    ///      Tries both pair orderings since the factory hash is not symmetric.
    function _resolveMarket(address tokenIn, address tokenOut)
        internal
        view
        returns (IOrderbook orderbook, IOrderbook.Side side)
    {
        // Try tokenIn as base (sell side): market(base=tokenIn, quote=tokenOut)
        address market = factory.getMarketByPair(tokenIn, tokenOut);
        if (market != address(0)) {
            return (IOrderbook(market), IOrderbook.Side.Sell);
        }
        // Try tokenIn as quote (buy side): market(base=tokenOut, quote=tokenIn)
        market = factory.getMarketByPair(tokenOut, tokenIn);
        if (market != address(0)) {
            return (IOrderbook(market), IOrderbook.Side.Buy);
        }
        revert MarketNotFound();
    }

    // ============ Receive ============

    /// @notice Receive ETH (only from WETH contract during unwrap)
    receive() external payable {
        if (msg.sender != address(weth)) revert OnlyWETH();
    }
}
