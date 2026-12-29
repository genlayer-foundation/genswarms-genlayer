# Changelog

## 0.1.0 — unreleased

- GenVM calldata encode/decode, `txCalldata` for calls and deploys.
- `addTransaction` encoding for GenLayer consensus contracts v0.6.x, tx id from receipt logs.
- Explicit `messageAllocations` (`MessageAllocation`, `message_allocations:` option), as
  genlayer-js 2.2.0 encodes them; empty by default (the shared `totalMessageFees` pool).
- Fees: live fee policy, genlayer-js default distribution, `calculateRoundFees`.
- Status / execution-result / result codes and lifecycle, as genlayer-js maps them.
- `Client`: write, deploy, `gen_call` read, status, `await_status` to FINALIZED.
- Vectors generated with genlayer-js 2.2.0 (`scripts/vectors/`).
- Network profiles: Bradbury Phase 3, Clarke.
- `Client.status/2` reads only the stored status while a tx is processing (1 `eth_call`
  instead of 3); `execution_result` and `result` are `nil` and `successful` is `false`
  until it is decided.
- `Network.transaction_manager/2`: the TransactionManager address, looked up once and
  cached when a profile does not pin it (Clarke), instead of 2 extra calls per status
  read. `resolve_transaction_manager/2` takes `rpc_mod:`.
- `Client.status/2`: a tx that finalized without a majority (undetermined, validators
  timeout) is no longer `successful`, although its leader finished with a return.
- Resuming a known action only waits for its receipt. It could submit an empty transaction
  if the signer dropped the action (nonce used by another program) in between.
