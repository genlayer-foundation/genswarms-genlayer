defmodule Genswarms.GenLayer.MessageAllocation do
  @moduledoc """
  Explicit message-fee allocations for `addTransaction` (`MessageFeeAllocationNode[]`).

  A transaction that emits messages (an internal call to another intelligent contract,
  or an external message such as a bridge dispatch) can fund each one with its own
  budget instead of the shared Mode 1 pool (`FeesDistribution.totalMessageFees` with no
  allocations). Normalisation matches genlayer-js 2.2.0 `normalizeMessageFeeAllocations`:

    * `message_type` — `:external` (0) or `:internal` (1); required.
    * `recipient` — address; required.
    * `budget` — wei; default 0.
    * `on_acceptance` — default `true` for internal messages, `false` for external ones.
    * `parent_index` — index of the parent allocation; default `root_parent_index/0`
      (2^256 - 1, a top-level message).
    * `call_key` — 32 bytes; default `call_key_wildcard/0` (matches any call).
    * `fee_params` — bytes; default empty. For external messages see
      `external_fee_params/2`.

  Fields may be given as a keyword list or map with snake_case atom keys, or as a map with
  genlayer-js camelCase string keys.

  `total_message_fees/1` is the `totalMessageFees` genlayer-js derives from allocations
  when it estimates fees: the sum of the budgets of external and top-level messages.
  """

  alias Genswarms.Evm.{Abi, Address}

  @root_parent_index Integer.pow(2, 256) - 1
  # keccak256 of the empty string, as genlayer-js CALL_KEY_WILDCARD.
  @call_key_wildcard Base.decode16!(
                       "C5D2460186F7233C927E7DB2DCC703C0E500B653CA82273B7BFAD8045D85A470"
                     )
  @call_key_unnamed <<0::256>>

  @enforce_keys [:message_type, :recipient]
  defstruct [
    :message_type,
    :recipient,
    :on_acceptance,
    budget: 0,
    parent_index: @root_parent_index,
    call_key: @call_key_wildcard,
    fee_params: <<>>
  ]

  @type t :: %__MODULE__{}

  @doc "Parent index of a top-level message (2^256 - 1)."
  def root_parent_index, do: @root_parent_index

  @doc "Call key matching any call (32 bytes)."
  def call_key_wildcard, do: @call_key_wildcard

  @doc "Call key of a deploy or unnamed call (32 zero bytes)."
  def call_key_unnamed, do: @call_key_unnamed

  @doc "ABI type of one `MessageFeeAllocationNode`."
  def abi_type do
    {:tuple, [{:uint, 8}, :bool, {:uint, 256}, :address, {:bytes, 32}, {:uint, 256}, :bytes]}
  end

  @doc "Normalise one allocation (struct, keyword list or map). Raises `ArgumentError`."
  def new(%__MODULE__{} = a), do: validate!(a)

  def new(fields) when is_list(fields), do: fields |> Map.new() |> new()

  def new(%{} = fields) do
    get = fn snake, camel -> Map.get(fields, snake, Map.get(fields, camel)) end

    message_type = message_type!(get.(:message_type, "messageType"))

    on_acceptance =
      case get.(:on_acceptance, "onAcceptance") do
        nil -> message_type != 0
        v when is_boolean(v) -> v
        other -> raise ArgumentError, "on_acceptance must be a boolean, got: #{inspect(other)}"
      end

    validate!(%__MODULE__{
      message_type: message_type,
      recipient: get.(:recipient, "recipient") || raise(ArgumentError, "recipient is required"),
      on_acceptance: on_acceptance,
      budget: uint!(get.(:budget, "budget"), 0, "budget"),
      parent_index: uint!(get.(:parent_index, "parentIndex"), @root_parent_index, "parent_index"),
      call_key: bytes!(get.(:call_key, "callKey"), @call_key_wildcard, "call_key"),
      fee_params: bytes!(get.(:fee_params, "feeParams"), <<>>, "fee_params")
    })
  end

  @doc "Normalise a list of allocations (`nil` is the empty list)."
  def normalize(nil), do: []
  def normalize(list) when is_list(list), do: Enum.map(list, &new/1)

  @doc "ABI tuple value for one allocation."
  def to_abi(%__MODULE__{} = a) do
    {a.message_type, a.on_acceptance, a.parent_index, Address.to_bytes(a.recipient), a.call_key,
     a.budget, a.fee_params}
  end

  @doc """
  `totalMessageFees` for a set of allocations: the budgets of external and top-level
  messages (child internal messages are paid out of their parent's budget).
  """
  def total_message_fees(allocations) do
    allocations
    |> normalize()
    |> Enum.filter(&(&1.message_type == 0 or &1.parent_index == @root_parent_index))
    |> Enum.map(& &1.budget)
    |> Enum.sum()
  end

  @doc "`feeParams` for an external message (genlayer-js `encodeExternalMessageFeeParams`)."
  def external_fee_params(gas_limit \\ 0, max_gas_price \\ 0)
      when is_integer(gas_limit) and gas_limit >= 0 and is_integer(max_gas_price) and
             max_gas_price >= 0 do
    Abi.encode_constructor([{:tuple, [{:uint, 256}, {:uint, 256}]}], [{gas_limit, max_gas_price}])
  end

  defp validate!(%__MODULE__{} = a) do
    message_type!(a.message_type)
    Address.to_bytes(a.recipient)

    if not is_boolean(a.on_acceptance),
      do: raise(ArgumentError, "on_acceptance must be a boolean")

    if byte_size(a.call_key) != 32, do: raise(ArgumentError, "call_key must be 32 bytes")
    a
  end

  defp message_type!(t) when t in [0, :external, "external"], do: 0
  defp message_type!(t) when t in [1, :internal, "internal"], do: 1

  defp message_type!(other),
    do:
      raise(ArgumentError, "message_type must be :external or :internal, got: #{inspect(other)}")

  defp uint!(nil, default, _name), do: default
  defp uint!(v, _default, _name) when is_integer(v) and v >= 0 and v <= @root_parent_index, do: v

  defp uint!(v, default, name) when is_binary(v) do
    case Integer.parse(v) do
      {n, ""} -> uint!(n, default, name)
      _ -> raise ArgumentError, "#{name} must be a uint256, got: #{inspect(v)}"
    end
  end

  defp uint!(v, _default, name),
    do: raise(ArgumentError, "#{name} must be a uint256, got: #{inspect(v)}")

  defp bytes!(nil, default, _name), do: default

  defp bytes!("0x" <> hex, _default, name) do
    case Base.decode16(hex, case: :mixed) do
      {:ok, bytes} -> bytes
      :error -> raise ArgumentError, "#{name} must be 0x-hex bytes"
    end
  end

  defp bytes!(raw, _default, _name) when is_binary(raw), do: raw
end
