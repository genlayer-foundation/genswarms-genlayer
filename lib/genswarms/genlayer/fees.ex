defmodule Genswarms.GenLayer.Fees do
  @moduledoc """
  Transaction fees on fee-enabled GenLayer networks (Bradbury Phase 3 and later).

  A write carries a `FeesDistribution` (budgets and price caps the sender agrees to) and
  pays a deposit with the EVM tx:

      value = userValue + feeValue
      feeValue = FeeManager.calculateRoundFees(distribution, numOfInitialValidators, 0)
                 + distribution.totalMessageFees

  which is what genlayer-js 2.2.0 `_resolveTransactionFees` computes. `estimate/2` builds
  the distribution the way genlayer-js `estimateFeesDistribution` does from the live fee
  policy: leader 100 / validator 200 time units, `appealRounds` 0, one rotation budget per
  round equal to the network's max rotations, an execution budget of
  `max(500_000, proposeReceipt floor, receiptGasPrice × 100_000_000)`, and price caps at
  120% of the current prices (`(price × 12000 + 9999) / 10000`).

  The execution budget is a default, not a measurement: genlayer-js can also size it from
  a `gen_call` simulation (`estimateTransactionFeesForWrite`). Pass an explicit
  distribution for contracts that need more.
  """

  alias Genswarms.Evm.{Abi, Rpc}
  alias Genswarms.GenLayer.MessageAllocation

  defstruct leader_timeunits_allocation: 0,
            validator_timeunits_allocation: 0,
            appeal_rounds: 0,
            execution_budget_per_round: 0,
            execution_consumed: 0,
            total_message_fees: 0,
            rotations: [],
            max_price_gen_per_time_unit: 0,
            storage_fee_max_gas_price: 0,
            receipt_fee_max_gas_price: 0

  @type t :: %__MODULE__{}

  @headroom_bps 12_000
  @default_leader_timeunits 100
  @default_validator_timeunits 200
  @default_execution_budget 500_000
  @default_execution_gas 100_000_000
  @min_terminal_output_bytes 64
  @parent_message_receipt_headroom 10_000

  # Static mirror of genlayer-js VALIDATORS_PER_ROUND; the chain is authoritative
  # (`read_validators_per_round/3`).
  @validators_per_round [
    5,
    7,
    11,
    13,
    23,
    25,
    47,
    49,
    95,
    97,
    191,
    193,
    383,
    385,
    767,
    769,
    1535,
    1537
  ]

  @doc "ABI type of `FeesDistribution`."
  def abi_type do
    {:tuple,
     [
       {:uint, 256},
       {:uint, 256},
       {:uint, 256},
       {:uint, 256},
       {:uint, 256},
       {:uint, 256},
       {:array, {:uint, 256}},
       {:uint, 256},
       {:uint, 256},
       {:uint, 256}
     ]}
  end

  @doc "ABI tuple value for a distribution."
  def to_abi(%__MODULE__{} = d) do
    {d.leader_timeunits_allocation, d.validator_timeunits_allocation, d.appeal_rounds,
     d.execution_budget_per_round, d.execution_consumed, d.total_message_fees, d.rotations,
     d.max_price_gen_per_time_unit, d.storage_fee_max_gas_price, d.receipt_fee_max_gas_price}
  end

  @doc "Build from a camelCase map (genlayer-js shape) or keyword list of snake_case fields."
  def new(fields) when is_list(fields), do: struct!(__MODULE__, fields)

  def new(%{} = js) do
    get = fn k -> js |> Map.get(k, 0) |> to_int() end

    %__MODULE__{
      leader_timeunits_allocation: get.("leaderTimeunitsAllocation"),
      validator_timeunits_allocation: get.("validatorTimeunitsAllocation"),
      appeal_rounds: get.("appealRounds"),
      execution_budget_per_round: get.("executionBudgetPerRound"),
      execution_consumed: get.("executionConsumed"),
      total_message_fees: get.("totalMessageFees"),
      rotations: js |> Map.get("rotations", []) |> Enum.map(&to_int/1),
      max_price_gen_per_time_unit: get.("maxPriceGenPerTimeUnit"),
      storage_fee_max_gas_price: get.("storageFeeMaxGasPrice"),
      receipt_fee_max_gas_price: get.("receiptFeeMaxGasPrice")
    }
  end

  defp to_int(v) when is_integer(v), do: v
  defp to_int(v) when is_binary(v), do: String.to_integer(v)

  @doc """
  Read the live fee policy from the FeeManager:
  `%{enabled, gen_per_time_unit, storage_unit_price, receipt_gas_price, execution_budget_floor}`.
  """
  def read_policy(rpc, fee_manager) do
    with {:ok, [gen]} <- view(rpc, fee_manager, "GENPerTimeUnit", [], [], [{:uint, 256}]),
         {:ok, [storage]} <- view(rpc, fee_manager, "storageUnitPrice", [], [], [{:uint, 256}]),
         {:ok, [quoted]} <- view(rpc, fee_manager, "quoteGasPrice", [], [], [{:uint, 256}]),
         {:ok, [wrapper]} <- view(rpc, fee_manager, "receiptWrapperBytes", [], [], [{:uint, 256}]),
         {:ok, [derived]} <-
           view(rpc, fee_manager, "useChainDerivedReceiptPrice", [], [], [:bool]) do
      enabled = derived or gen > 0 or storage > 0 or quoted > 0
      network_price = if enabled, do: Rpc.gas_price(rpc), else: 0
      receipt_gas_price = max(quoted, network_price)

      cond do
        enabled and receipt_gas_price == 0 ->
          {:error, :zero_receipt_gas_price}

        receipt_gas_price > 0 ->
          with {:ok, [propose_gas]} <-
                 view(
                   rpc,
                   fee_manager,
                   "estimateProposeReceiptGas",
                   [{:uint, 256}],
                   [wrapper + @min_terminal_output_bytes],
                   [{:uint, 256}],
                   gas_price: receipt_gas_price
                 ) do
            {:ok,
             policy(enabled, gen, storage, receipt_gas_price, receipt_gas_price * propose_gas)}
          end

        true ->
          {:ok, policy(enabled, gen, storage, 0, 0)}
      end
    end
  end

  defp policy(enabled, gen, storage, receipt, floor) do
    %{
      enabled: enabled,
      gen_per_time_unit: gen,
      storage_unit_price: storage,
      receipt_gas_price: receipt,
      execution_budget_floor: floor
    }
  end

  @doc """
  Distribution with genlayer-js defaults for a policy. Options override any field
  (`appeal_rounds:`, `rotations:`, `execution_budget_per_round:`, …) and
  `max_rotations:` (the per-round rotation budget, default 3).

  `message_allocations:` (see `Genswarms.GenLayer.MessageAllocation`) sets the default
  `total_message_fees` to the budgets of the external and top-level messages, and, as
  genlayer-js does for a transaction that emits messages, adds
  `receipt_gas_price × 10_000` of receipt headroom to the default execution budget.
  """
  def estimate(policy, opts \\ []) do
    appeal_rounds = Keyword.get(opts, :appeal_rounds, 0)
    max_rotations = Keyword.get(opts, :max_rotations, 3)
    allocations = opts |> Keyword.get(:message_allocations) |> MessageAllocation.normalize()

    total_message_fees =
      Keyword.get_lazy(opts, :total_message_fees, fn ->
        MessageAllocation.total_message_fees(allocations)
      end)

    emits_messages? = allocations != [] or total_message_fees > 0

    execution_budget =
      if emits_messages?,
        do:
          default_execution_budget(policy) +
            policy.receipt_gas_price * @parent_message_receipt_headroom,
        else: default_execution_budget(policy)

    defaults = %__MODULE__{
      leader_timeunits_allocation: if(policy.enabled, do: @default_leader_timeunits, else: 0),
      validator_timeunits_allocation:
        if(policy.enabled, do: @default_validator_timeunits, else: 0),
      appeal_rounds: appeal_rounds,
      execution_budget_per_round: execution_budget,
      execution_consumed: 0,
      total_message_fees: total_message_fees,
      rotations: List.duplicate(max_rotations, appeal_rounds + 1),
      max_price_gen_per_time_unit: headroom(policy.gen_per_time_unit),
      storage_fee_max_gas_price: headroom(policy.storage_unit_price),
      receipt_fee_max_gas_price: headroom(policy.receipt_gas_price)
    }

    struct!(defaults, Keyword.drop(opts, [:max_rotations, :message_allocations]))
  end

  defp default_execution_budget(%{enabled: false}), do: 0

  defp default_execution_budget(%{storage_unit_price: 0, receipt_gas_price: 0}), do: 0

  defp default_execution_budget(p),
    do:
      Enum.max([
        @default_execution_budget,
        p.execution_budget_floor,
        p.receipt_gas_price * @default_execution_gas
      ])

  @doc "Price cap with 20% headroom, rounded up (genlayer-js `withCapHeadroom`)."
  def headroom(0), do: 0
  def headroom(v), do: div(v * @headroom_bps + 9_999, 10_000)

  @doc "True when the distribution requires a fee deposit at all."
  def requires_deposit?(%__MODULE__{} = d) do
    d.leader_timeunits_allocation != 0 or d.validator_timeunits_allocation != 0 or
      d.execution_budget_per_round != 0 or d.total_message_fees != 0
  end

  @doc """
  `feeValue` for a distribution: `calculateRoundFees(d, validators, 0) + totalMessageFees`.
  Zero when the distribution requires no deposit.
  """
  def fee_value(rpc, fee_manager, %__MODULE__{} = d, num_of_initial_validators) do
    if requires_deposit?(d) do
      with {:ok, [round_fees]} <-
             view(
               rpc,
               fee_manager,
               "calculateRoundFees",
               [abi_type(), {:uint, 256}, {:uint, 256}],
               [to_abi(d), num_of_initial_validators, 0],
               [{:uint, 256}]
             ) do
        {:ok, round_fees + d.total_message_fees}
      end
    else
      {:ok, 0}
    end
  end

  @doc "Validators in round `n` (static table mirroring genlayer-js)."
  def validators_per_round(round) when round >= 0 and round < length(@validators_per_round),
    do: Enum.at(@validators_per_round, round)

  @doc "Validators in round `n`, read from the FeeManager (authoritative)."
  def read_validators_per_round(rpc, fee_manager, round) do
    with {:ok, [n]} <-
           view(rpc, fee_manager, "getValidatorsPerRound", [{:uint, 256}], [round], [{:uint, 256}]),
         do: {:ok, n}
  end

  defp view(rpc, to, name, types, args, out, opts \\ []) do
    data = "0x" <> Base.encode16(Abi.encode_call(name, types, args), case: :lower)

    tx =
      case Keyword.get(opts, :gas_price) do
        nil -> %{to: to, data: data}
        gp -> %{to: to, data: data, gasPrice: Rpc.int_to_hex(gp)}
      end

    with {:ok, "0x" <> hex} <- Rpc.call_tx(rpc, tx) do
      {:ok, Abi.decode_result(out, Base.decode16!(hex, case: :mixed))}
    end
  rescue
    e -> {:error, {:fee_read_failed, name, Exception.message(e)}}
  end
end
