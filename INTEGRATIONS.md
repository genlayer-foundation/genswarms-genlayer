# INTEGRATIONS — genswarms-genlayer

A library: no ports, no inbound consumers. All transport goes through
`genswarms-evm` (`Genswarms.Evm.Rpc`, curl, URL in a 0600 config file); endpoints come from
the `Genswarms.GenLayer.Network` the host builds.

## Outbound

| # | To | Transport | Auth | Endpoint | Cadence | Degrades to | Code |
|---|---|---|---|---|---|---|---|
| 1 | GenLayer chain RPC (`eth_call`): FeeManager policy + `calculateRoundFees`, ConsensusData / TransactionManager status, AddressManager lookup | JSON-RPC via genswarms-evm | none (public RPC) or a key in the host-supplied URL | `network.chain_rpc`; built-in profiles default to `https://rpc.testnet-chain.genlayer.com` | fee reads: 7 calls per new write (none when `fees:` given or the action key is known); status: 1 call per poll while processing, 3 once decided, default every 3 s up to 30 min; TransactionManager lookup (2 calls) once per VM when the profile does not pin it (Clarke) | `{:error, _}`; `await_status` retries until its deadline | `lib/genswarms/genlayer/fees.ex:278`, `lib/genswarms/genlayer/client.ex:301`, `lib/genswarms/genlayer/network.ex:123` |
| 2 | ConsensusMain `addTransaction` (payable EVM tx) | signed raw tx through `Genswarms.Evm.Chain` / `Signer` (ledger, nonce authority) | the host's `Genswarms.Evm.Key` | `network.consensus_main` on `network.chain_rpc` | one per new `action_key`; `value` = user value + fee deposit, which includes the message budgets (`totalMessageFees`: a shared pool, or derived from explicit `message_allocations`) | see genswarms-evm (no double send; `{:error, _}`) | `lib/genswarms/genlayer/client.ex:88` |
| 3 | GenLayer node RPC `gen_call` (reads) | JSON-RPC via genswarms-evm | host-supplied URL | `network.genlayer_rpc` (no default: the public chain RPC does not serve `gen_*`) | per `Client.read/5` | `{:error, :genlayer_rpc_not_configured}` when unset; `{:error, _}` otherwise | `lib/genswarms/genlayer/client.ex:169` |

## Inbound

None.

## Environment variables

None read by library code. Tests only: `GENLAYER_NODE_RPC`, `GENLAYER_READ_CONTRACT`,
`GENLAYER_READ_METHOD` (`test/integration_test.exs`).

## Dev tooling

`scripts/vectors/gen_vectors.mjs` runs genlayer-js 2.2.0 against a local mock JSON-RPC on
127.0.0.1 (no network besides `npm install`), with a public, well-known dev key.

## Build-time sources

`mix deps.get` fetches `genlayer-foundation/genswarms-evm` from GitHub, unless a sibling
checkout exists or `GENSWARMS_EVM_PATH` points at a local copy (`mix.exs:43`).
