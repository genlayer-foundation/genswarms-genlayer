# genswarms-genlayer

GenLayer transactions for [genswarms](https://github.com/genlayerlabs/genswarms)
swarms, in Elixir. Built on [`genswarms-evm`](https://github.com/genlayer-foundation/genswarms-evm):
a GenLayer write **is** an EVM transaction (a payable `ConsensusMain.addTransaction` on
the GenLayer chain), so it rides the same nonce-authority signer and durable action-key
ledger. One action key, at most one GenLayer transaction, across retries and restarts.

Compatibility: GenLayer consensus contracts v0.6.x (Bradbury Phase 3, Clarke), byte-for-byte with
genlayer-js 2.2.0 (see Verification).

```elixir
net = Genswarms.GenLayer.Network.profile(:bradbury, genlayer_rpc: node_rpc_url)
chain = Genswarms.Evm.Chain.new(rpc: net.chain_rpc, chain_id: net.chain_id, signer: signer)
gl = Genswarms.GenLayer.Client.new(net, chain: chain)

{:ok, %{tx_id: id}} =
  Genswarms.GenLayer.Client.write(gl, "market-7:resolve:1", oracle,
    "resolve_with_attempt", [evidence_url, "1"])

{:ok, %{status: :finalized, successful: true}} = Genswarms.GenLayer.Client.await_status(gl, id)
{:ok, %{"status" => _} = dict} = Genswarms.GenLayer.Client.read(gl, oracle, "get_dict")
```

## Install

```elixir
# mix.exs of the host app; genswarms itself is a peer dependency the host supplies
{:genswarms_genlayer, github: "genlayer-foundation/genswarms-genlayer"}
```

It depends on `genswarms_evm` from `genlayer-foundation/genswarms-evm`. To develop against a
local checkout, keep it next to this one (`../genswarms-evm`) or set `GENSWARMS_EVM_PATH` to
an absolute path.

## Public API

| Module | Functions |
|---|---|
| `Calldata` | `encode/1`, `decode/1`, `decode!/1`, `address/1`, `call_object/3`, `uleb/1` |
| `TxData` | `call/4`, `deploy/4`, `decode/1` |
| `Consensus` | `add_transaction/1`, `add_transaction_types/0`, `tx_from_receipt/2`, `tx_view/2`, event topics |
| `Fees` | `read_policy/2`, `estimate/2`, `fee_value/4`, `headroom/1`, `requires_deposit?/1`, `validators_per_round/1`, `read_validators_per_round/3`, `new/1` |
| `MessageAllocation` | `new/1`, `normalize/1`, `to_abi/1`, `total_message_fees/1`, `external_fee_params/2`, `root_parent_index/0`, `call_key_wildcard/0`, `call_key_unnamed/0` |
| `Status` | `status_name/1`, `execution_result_name/1`, `result_name/1`, `lifecycle/2`, `successful?/2`, `successful?/3`, `decided?/1`, `final?/1`, `wire_name/1` |
| `Network` | `profile/2` (`:bradbury`, `:clarke`), `custom/1`, `resolve_transaction_manager/2`, `transaction_manager/2` (cached) |
| `Client` | `new/2`, `write/6`, `deploy/5`, `read/5`, `gen_call_params/4`, `status/2`, `await_status/3` |

All modules are under `Genswarms.GenLayer.`

### Value mapping (GenVM calldata)

`nil`/booleans/integers (any size) map directly; **binaries are strings**; raw bytes are
`{:bytes, bin}`; addresses are `%Calldata.Address{}` (`Calldata.address("0x…")`); lists
are arrays; maps (string or atom keys) are maps, keys sorted by code point. No floats.

## How a write works

1. `TxData.call/4` → `RLP([calldata({"": method, "args": [...]}), leaderOnly])`.
2. Fees (unless given): `Fees.read_policy/2` reads FeeManager (`GENPerTimeUnit`,
   `storageUnitPrice`, `quoteGasPrice`, `receiptWrapperBytes`,
   `useChainDerivedReceiptPrice`, `estimateProposeReceiptGas`), `Fees.estimate/2` builds
   genlayer-js's default distribution, `Fees.fee_value/4` calls `calculateRoundFees`.
   EVM `value = userValue + feeValue`.
3. `Consensus.add_transaction/1` encodes `addTransaction(AddTransactionParams)`; the tx
   is submitted through `Genswarms.Evm.Chain.send/5` under the caller's action key.
4. The GenLayer tx id is read from the receipt's `NewTransaction` (or
   `CreatedTransaction`) log emitted by ConsensusMain.
5. `await_status/3` polls `ConsensusData.getStoredTransactionStatus` (plain `eth_call`)
   until `FINALIZED` (or `CANCELED`); once the tx is decided each poll also reads
   `TransactionManager.getTxExecutionResult` and `getResult`. While it is still
   processing, `status/2` makes one call and returns `execution_result: nil`,
   `result: nil`, `successful: false`. Only `FINALIZED` is irreversible; `ACCEPTED` can be
   appealed.

## Funding messages

A transaction whose contract emits messages (a call to another intelligent contract, a
child deploy, an external message) must fund them. Two ways, as in genlayer-js 2.2.0:

- **Shared pool** (default): no allocations; set `total_message_fees` on the distribution
  (`fee_opts: [total_message_fees: wei]`, or in an explicit `fees:`).
- **Explicit allocations**: `message_allocations: [...]` on `write/6` / `deploy/5`, one
  entry per message (`message_type: :internal | :external`, `recipient`, `budget`, and
  optionally `on_acceptance`, `parent_index`, `call_key`, `fee_params`; see
  `Genswarms.GenLayer.MessageAllocation` for the defaults). When fees are estimated,
  `total_message_fees` is derived from them (external and top-level budgets).

```elixir
Client.write(gl, "job-9:publish", relay, "publish", [],
  message_allocations: [
    [message_type: :external, recipient: outbox, budget: 50_000_000_000_000_000,
     fee_params: MessageAllocation.external_fee_params(200_000, 1_000_000_000)]
  ])
```

Re-calling `write/6` with a known action key makes no fee reads and signs nothing: the
signer returns the recorded EVM tx and its receipt yields the same tx id.

## Reads need a GenLayer node

`gen_call` is served by GenLayer nodes, **not** by the public chain RPC
(`https://rpc.testnet-chain.genlayer.com` answers "method gen_call does not exist").
Set `genlayer_rpc` on the network. Status polling needs only the chain RPC.

## Verification

`test/vectors/genlayer_js_2.2.0.json` is generated by `scripts/vectors/gen_vectors.mjs`
using genlayer-js 2.2.0 itself: 32 calldata values (ints across sizes and signs, unicode,
bytes, addresses, nested maps with unsorted keys), 21 call/deploy payloads (including the
IntelligentOracle v2 methods, kwargs, leader-only), the exact `gen_call` params of
`readContract`, and **three full signed EVM transactions** (a write, a deploy, and a write with explicit
`messageAllocations`) captured from `client.writeContract` / `client.deployContract`
against a local mock RPC with a public dev key, plus the allocation defaults of
`normalizeMessageFeeAllocations`. The Elixir side reproduces every vector byte for byte,
including all three raw signed transactions.

Live (`mix test --only integration`, read-only, no key): status of a known Bradbury
Phase 3 transaction, fee policy, `getValidatorsPerRound`, `calculateRoundFees`, and the
TransactionManager address via AddressManager. A `gen_call` test runs when
`GENLAYER_NODE_RPC` and `GENLAYER_READ_CONTRACT` are set.

## Why a separate package from genswarms-evm

The consensus ABI moves with protocol releases (Phase 2 → Phase 3 → Clarke each changed
`addTransaction` or fees); EVM signing and the ledger do not. EVM-only users (relayers,
settlement keepers) should not carry GenLayer encoding, and this package's vector
tooling (node + genlayer-js) stays out of the EVM package. The two release independently;
this one depends on `genswarms_evm` from git (see Install).

## Not covered (yet)

- Simulation-sized execution budgets (genlayer-js `estimateTransactionFeesForWrite`); the
  default budget is used unless you pass `fees:`.
- Appeals, `cancelTransaction`.
- Deriving message call keys and internal message fee params (genlayer-js
  `deriveInternalMessageCallKey`, `encodeInternalMessageFeeParams`); pass them as bytes.
- Full transaction decoding (`ConsensusData` + `BigRounds` struct reads); status uses the
  scalar views above.
- Studio / localnet (`sim_*`) networks.

## Checks

`checks/run.sh` — brand gate, formatter, `mix test`.

## License

MIT
