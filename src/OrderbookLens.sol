// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Orderbook} from "./Orderbook.sol";

/// @title OrderbookLens
/// @notice Stateless periphery contract providing aggregated view functions for any Orderbook instance
/// @dev Reads from Orderbook's simple getters to compute aggregated views off-chain.
///      This keeps the Orderbook bytecode small (reducing Factory deploy size).
contract OrderbookLens {
    /// @notice Get active orders for a user
    /// @param ob The Orderbook to query
    /// @param user The user address
    /// @return activeOrders Array of active orders
    function getActiveOrders(Orderbook ob, address user) external view returns (Orderbook.Order[] memory) {
        return getActiveOrdersPaginated(ob, user, 500);
    }

    /// @notice Get active orders with a maximum result limit
    /// @param ob The Orderbook to query
    /// @param user The user address
    /// @param maxResults Maximum number of orders to return
    /// @return activeOrders Array of active, non-expired orders (up to maxResults)
    function getActiveOrdersPaginated(Orderbook ob, address user, uint256 maxResults)
        public
        view
        returns (Orderbook.Order[] memory)
    {
        uint256[] memory orderIds = ob.getUserOrders(user);

        // Single pass: collect up to maxResults active orders
        Orderbook.Order[] memory temp =
            new Orderbook.Order[](orderIds.length < maxResults ? orderIds.length : maxResults);
        uint256 count = 0;
        for (uint256 i = 0; i < orderIds.length && count < maxResults; i++) {
            Orderbook.Order memory order = ob.getOrder(orderIds[i]);
            if (order.active) {
                temp[count] = order;
                count++;
            }
        }

        // Trim to actual count
        Orderbook.Order[] memory activeOrders = new Orderbook.Order[](count);
        for (uint256 i = 0; i < count; i++) {
            activeOrders[i] = temp[i];
        }

        return activeOrders;
    }

    /// @notice Get the current spread (best ask - best bid)
    /// @param ob The Orderbook to query
    /// @return spread The spread amount
    /// @return hasBothSides Whether both bid and ask sides have orders
    function getSpread(Orderbook ob) external view returns (uint256 spread, bool hasBothSides) {
        uint256 bestBid = ob.getBestBid();
        uint256 bestAsk = ob.getBestAsk();

        if (bestBid == 0 || bestAsk == 0) {
            return (0, false);
        }

        if (bestAsk > bestBid) {
            return (bestAsk - bestBid, true);
        }

        return (0, true);
    }

    /// @notice Get the mid price
    /// @param ob The Orderbook to query
    /// @return midPrice The mid price between best bid and best ask
    /// @return valid Whether both sides have orders
    function getMidPrice(Orderbook ob) external view returns (uint256 midPrice, bool valid) {
        uint256 bestBid = ob.getBestBid();
        uint256 bestAsk = ob.getBestAsk();

        if (bestBid == 0 || bestAsk == 0) {
            return (0, false);
        }

        return ((bestBid + bestAsk) / 2, true);
    }

    /// @notice Get orderbook depth (aggregated amounts at each price level)
    /// @param ob The Orderbook to query
    /// @param side Buy or Sell
    /// @param maxLevels Maximum number of price levels to return
    /// @return prices Array of price levels
    /// @return amounts Array of aggregated amounts at each price level
    function getOrderbookDepth(Orderbook ob, Orderbook.Side side, uint256 maxLevels)
        external
        view
        returns (uint256[] memory prices, uint256[] memory amounts)
    {
        // Walk the linked list directly from the best price, only up to maxLevels.
        // Buy side: best bid = highest price, walk down via getPrevPriceLevel
        // Sell side: best ask = lowest price, walk up via getNextPriceLevel
        uint256 price = side == Orderbook.Side.Buy
            ? ob.getHighestPriceLevel(side)
            : ob.getLowestPriceLevel(side);

        // First pass: count available levels (up to maxLevels)
        uint256 levels;
        {
            uint256 p = price;
            while (p != 0 && levels < maxLevels) {
                unchecked { levels++; }
                p = side == Orderbook.Side.Buy
                    ? ob.getPrevPriceLevel(side, p)
                    : ob.getNextPriceLevel(side, p);
            }
        }

        prices = new uint256[](levels);
        amounts = new uint256[](levels);

        for (uint256 i = 0; i < levels; i++) {
            prices[i] = price;
            amounts[i] = _getAmountAtPrice(ob, side, price);
            price = side == Orderbook.Side.Buy
                ? ob.getPrevPriceLevel(side, price)
                : ob.getNextPriceLevel(side, price);
        }
    }

    /// @notice Get orderbook depth for both sides (bids and asks)
    /// @param ob The Orderbook to query
    /// @param maxLevels Maximum number of price levels to return per side
    /// @return bidPrices Best bid prices (highest first)
    /// @return bidAmounts Aggregated amounts at each bid price
    /// @return askPrices Best ask prices (lowest first)
    /// @return askAmounts Aggregated amounts at each ask price
    function getOrderbook(Orderbook ob, uint256 maxLevels)
        external
        view
        returns (
            uint256[] memory bidPrices,
            uint256[] memory bidAmounts,
            uint256[] memory askPrices,
            uint256[] memory askAmounts
        )
    {
        // Get bids (buy side) - walk from highest price downward
        uint256 price = ob.getHighestPriceLevel(Orderbook.Side.Buy);
        uint256 bidLevels;
        {
            uint256 p = price;
            while (p != 0 && bidLevels < maxLevels) {
                unchecked { bidLevels++; }
                p = ob.getPrevPriceLevel(Orderbook.Side.Buy, p);
            }
        }

        bidPrices = new uint256[](bidLevels);
        bidAmounts = new uint256[](bidLevels);

        for (uint256 i = 0; i < bidLevels; i++) {
            bidPrices[i] = price;
            bidAmounts[i] = _getAmountAtPrice(ob, Orderbook.Side.Buy, price);
            price = ob.getPrevPriceLevel(Orderbook.Side.Buy, price);
        }

        // Get asks (sell side) - walk from lowest price upward
        price = ob.getLowestPriceLevel(Orderbook.Side.Sell);
        uint256 askLevels;
        {
            uint256 p = price;
            while (p != 0 && askLevels < maxLevels) {
                unchecked { askLevels++; }
                p = ob.getNextPriceLevel(Orderbook.Side.Sell, p);
            }
        }

        askPrices = new uint256[](askLevels);
        askAmounts = new uint256[](askLevels);

        for (uint256 i = 0; i < askLevels; i++) {
            askPrices[i] = price;
            askAmounts[i] = _getAmountAtPrice(ob, Orderbook.Side.Sell, price);
            price = ob.getNextPriceLevel(Orderbook.Side.Sell, price);
        }
    }

    /// @dev Helper to compute total active amount at a price level by reading orders externally
    function _getAmountAtPrice(Orderbook ob, Orderbook.Side side, uint256 price)
        internal
        view
        returns (uint256 totalAmount)
    {
        uint256[] memory orderIds = ob.getOrdersAtPrice(side, price);
        for (uint256 j = 0; j < orderIds.length; j++) {
            Orderbook.Order memory order = ob.getOrder(orderIds[j]);
            if (order.active) {
                totalAmount += order.amount - order.filled;
            }
        }
    }
}
