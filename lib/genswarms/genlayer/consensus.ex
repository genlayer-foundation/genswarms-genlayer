defmodule Genswarms.GenLayer.Consensus do
  @moduledoc """
  The consensus-contract surface a GenLayer client needs, for the GenLayer consensus
  contracts v0.6.x (Bradbury Phase 3, Clarke):

    * `ConsensusMainWithFees.addTransaction(AddTransactionParams)` — payable; submits a
      call (`recipient` = contract) or a deploy (`recipient` = zero address). Matches
      genlayer-js 2.2.0 `ADD_TRANSACTION_ABI_WITH_FEES`:

          struct AddTransactionParams {
            address sender; address recipient; uint256 numOfInitialValidators;
            uint256 maxRotations; uint256 validUntil; uint256 saltNonce; uint256 userValue;
            FeesDistribution feesDistribution; bytes txCalldata;
            MessageFeeAllocationNode[] messageAllocations;
          }

    * events `NewTransaction(bytes32 indexed txId, address indexed recipient, address indexed activator)`
      and `CreatedTransaction(bytes32 indexed txId, uint256 txSlot)` — the GenLayer tx id
      comes from the EVM receipt.
    * reads: `ConsensusData.getStoredTransactionStatus(bytes32) → uint8`,
      `TransactionManager.getTxExecutionResult(bytes32) → uint8`,
      `TransactionManager.getResult(bytes32) → uint8`.

  (A contract-to-contract path, the ghost contract's
  `addTransaction(uint256,uint256,bytes,uint256,FeesDistribution)`, exists too; an EOA
  runner does not use it.)
  """

  alias Genswarms.Evm.{Abi, Address, Keccak}
  alias Genswarms.GenLayer.{Fees, MessageAllocation}

  @zero_address "0x0000000000000000000000000000000000000000"

  def zero_address, do: @zero_address

  @doc "ABI type list of `addTransaction`."
  def add_transaction_types do
    [
      {:tuple,
       [
         :address,
         :address,
         {:uint, 256},
         {:uint, 256},
         {:uint, 256},
         {:uint, 256},
         {:uint, 256},
         Fees.abi_type(),
         :bytes,
         {:array, MessageAllocation.abi_type()}
       ]}
    ]
  end

  @doc """
  EVM calldata for `addTransaction`. `params`:
  `sender, recipient (nil = deploy), num_of_initial_validators, max_rotations, valid_until,
  fees (%Fees{}), tx_calldata` and optional `salt_nonce` (0), `user_value` (0),
  `message_allocations` (`[]`: messages are paid from the shared `totalMessageFees` pool,
  Mode 1; otherwise a list of `Genswarms.GenLayer.MessageAllocation` structs, keyword
  lists or maps, normalised the way genlayer-js 2.2.0 does).
  """
  def add_transaction(params) do
    p = Map.new(params)

    tuple =
      {Address.to_bytes(p.sender), Address.to_bytes(p[:recipient] || @zero_address),
       p.num_of_initial_validators, p.max_rotations, p.valid_until, Map.get(p, :salt_nonce, 0),
       Map.get(p, :user_value, 0), Fees.to_abi(p.fees), p.tx_calldata,
       p
       |> Map.get(:message_allocations)
       |> MessageAllocation.normalize()
       |> Enum.map(&MessageAllocation.to_abi/1)}

    Abi.encode_call("addTransaction", add_transaction_types(), [tuple])
  end

  @new_transaction_topic "0x" <>
                           Base.encode16(
                             Keccak.hash_256("NewTransaction(bytes32,address,address)"),
                             case: :lower
                           )
  @created_transaction_topic "0x" <>
                               Base.encode16(
                                 Keccak.hash_256("CreatedTransaction(bytes32,uint256)"),
                                 case: :lower
                               )

  def new_transaction_topic, do: @new_transaction_topic
  def created_transaction_topic, do: @created_transaction_topic

  @doc """
  GenLayer tx id (and recipient, when announced) from an `addTransaction` receipt.
  Only logs emitted by `consensus_main` count. `NewTransaction` wins over
  `CreatedTransaction` (the latter carries no recipient; it is emitted alone when the
  transaction is created but not yet ready to activate).

  `{:ok, %{tx_id: "0x…", recipient: "0x…" | nil}}` | `{:error, :no_transaction_event}`.
  """
  def tx_from_receipt(%{"logs" => logs}, consensus_main) when is_list(logs) do
    ours = Enum.filter(logs, &Address.eq?(&1["address"] || "", consensus_main))

    new_tx = Enum.find(ours, &match?([@new_transaction_topic | _], &1["topics"]))
    created = Enum.find(ours, &match?([@created_transaction_topic | _], &1["topics"]))

    cond do
      new_tx ->
        [_, tx_id, recipient | _] = new_tx["topics"]
        {:ok, %{tx_id: String.downcase(tx_id), recipient: topic_address(recipient)}}

      created ->
        [_, tx_id | _] = created["topics"]
        {:ok, %{tx_id: String.downcase(tx_id), recipient: nil}}

      true ->
        {:error, :no_transaction_event}
    end
  end

  def tx_from_receipt(_receipt, _consensus_main), do: {:error, :no_transaction_event}

  defp topic_address("0x" <> hex) when byte_size(hex) == 64,
    do: Address.checksum(String.slice(hex, 24, 40))

  @doc "Calldata for a one-`bytes32`-argument view (status/result reads)."
  def tx_view(name, "0x" <> tx_id_hex) do
    Abi.encode_call(name, [{:bytes, 32}], [Base.decode16!(tx_id_hex, case: :mixed)])
  end
end
