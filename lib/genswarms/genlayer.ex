defmodule Genswarms.GenLayer do
  @moduledoc """
  GenLayer transactions for genswarms swarms. A library package built on
  `genswarms-evm`: a GenLayer write is an EVM transaction to the consensus contract, so
  it rides the same nonce-authority signer and durable action-key ledger.

  | Module | Role |
  |---|---|
  | `Genswarms.GenLayer.Calldata` | GenVM calldata encode / decode |
  | `Genswarms.GenLayer.TxData` | `txCalldata` for calls and deploys (RLP wrapper) |
  | `Genswarms.GenLayer.Consensus` | `addTransaction` ABI, tx id from receipt logs, status views |
  | `Genswarms.GenLayer.Fees` | `FeesDistribution`, live fee policy, `feeValue`, validators per round |
  | `Genswarms.GenLayer.MessageAllocation` | explicit per-message fee budgets (`messageAllocations`) |
  | `Genswarms.GenLayer.Status` | status / execution-result / result codes, lifecycle, success |
  | `Genswarms.GenLayer.Network` | deployment profiles (`:bradbury`, `:clarke`, custom) |
  | `Genswarms.GenLayer.Client` | `write`, `deploy`, `read` (gen_call), `status`, `await_status` |

  Compatibility target: GenLayer consensus contracts v0.6.x, genlayer-js 2.2.0 (vectors in
  `test/vectors/`).
  """

  def version, do: unquote(Mix.Project.config()[:version])
end
