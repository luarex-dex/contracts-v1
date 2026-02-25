# LuaRex Contracts V1

On-chain central limit orderbook DEX with FIFO price-time priority matching.

## Architecture

`LuaRexVault` holds all user funds. Individual `Orderbook` markets are created by the `OrderbookFactory` and authorized to lock/unlock/settle through the vault. The `LuaRexRouterV1` provides user-facing order routing, ETH wrapping, and `swapExactInput` for single-transaction market orders.

Orders are matched using doubly-linked lists at each price level, giving O(1) removal and strict FIFO ordering. Supported order types: GTC, IOC, FOK, and PostOnly.

## Repository Structure

```
src/
├── LuaRexVault.sol         — Central vault for deposits, withdrawals, and trade settlement
├── Orderbook.sol           — Matching engine with doubly-linked list order book
├── OrderbookFactory.sol    — Market creation and admin operations
├── OrderbookDeployer.sol   — External deployer (keeps Factory under EIP-170)
├── LuaRexRouterV1.sol      — ETH wrapping, order routing, swaps, multicall
├── OrderbookLens.sol       — Read-only view helpers for orderbook data
└── Timelock.sol            — Time-delayed admin operations

test/                       — Unit, security, fuzz, invariant, and integration tests
script/                     — Deployment scripts
```

## Usage

```bash
forge install
forge build
forge test
```

## License

MIT
