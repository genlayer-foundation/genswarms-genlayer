defmodule Genswarms.GenLayer.MessageAllocationTest do
  # Explicit messageAllocations, checked byte-for-byte against genlayer-js 2.2.0
  # (`message_allocations` in the vector file; see scripts/vectors/gen_vectors.mjs).
  use ExUnit.Case, async: true

  alias Genswarms.Evm.Key.Local
  alias Genswarms.Evm.Transaction
  alias Genswarms.GenLayer.{Consensus, Fees, MessageAllocation, TxData}

  @vectors "test/vectors/genlayer_js_2.2.0.json" |> File.read!() |> Jason.decode!()
  @external_resource "test/vectors/genlayer_js_2.2.0.json"
  @m @vectors["message_allocations"]

  defp bin("0x" <> h), do: Base.decode16!(h, case: :mixed)

  test "constants match genlayer-js" do
    assert MessageAllocation.root_parent_index() == String.to_integer(@m["root_parent_index"])
    assert MessageAllocation.call_key_wildcard() == bin(@m["call_key_wildcard"])
    assert MessageAllocation.call_key_unnamed() == <<0::256>>
  end

  test "external fee params encode like encodeExternalMessageFeeParams" do
    p = @m["external_fee_params"]

    assert MessageAllocation.external_fee_params(
             String.to_integer(p["gas_limit"]),
             String.to_integer(p["max_gas_price"])
           ) == bin(p["encoded"])
  end

  test "normalisation fills the same defaults as normalizeMessageFeeAllocations" do
    normalized = MessageAllocation.normalize(@m["inputs"])

    for {got, want} <- Enum.zip(normalized, @m["normalized"]) do
      assert got.message_type == want["messageType"]
      assert got.on_acceptance == want["onAcceptance"]
      assert got.parent_index == String.to_integer(want["parentIndex"])
      assert String.downcase(got.recipient) == String.downcase(want["recipient"])
      assert got.call_key == bin(want["callKey"])
      assert got.budget == String.to_integer(want["budget"])
      assert got.fee_params == bin(want["feeParams"])
    end

    assert length(normalized) == length(@m["normalized"])
  end

  test "snake_case keyword input normalises to the same nodes" do
    [ext, child, root] = @m["inputs"]

    from_kw = [
      [
        message_type: :external,
        recipient: ext["recipient"],
        budget: 5000,
        fee_params: bin(ext["feeParams"])
      ],
      %{
        message_type: :internal,
        recipient: child["recipient"],
        budget: 7000,
        on_acceptance: false,
        parent_index: 0,
        call_key: MessageAllocation.call_key_unnamed(),
        fee_params: <<0x12, 0x34>>
      },
      [message_type: 1, recipient: root["recipient"], budget: 1000]
    ]

    assert MessageAllocation.normalize(from_kw) == MessageAllocation.normalize(@m["inputs"])
  end

  test "signed write with explicit allocations matches genlayer-js byte for byte" do
    s = @vectors["signed"]
    w = @m["write"]

    data =
      Consensus.add_transaction(%{
        sender: s["sender"],
        recipient: w["recipient"],
        num_of_initial_validators: s["num_of_initial_validators"],
        max_rotations: s["max_rotations"],
        valid_until: String.to_integer(s["valid_until"]),
        fees: Fees.new(w["distribution"]),
        tx_calldata: TxData.call(w["method"], w["args"]),
        message_allocations: @m["inputs"]
      })

    tx = %{
      nonce: s["nonce"],
      gas_price: String.to_integer(s["gas_price"]),
      gas: String.to_integer(s["gas"]),
      to: s["consensus_main"],
      value: String.to_integer(w["fee_value"]),
      chain_id: s["chain_id"],
      data: data
    }

    assert {:ok, {raw, _hash}} = Transaction.sign_legacy_with(tx, Local.new!(s["private_key"]))
    assert raw == w["raw"]
  end

  test "total_message_fees counts external and top-level budgets only" do
    # 5000 (external) + 1000 (top-level internal); the 7000 child is paid by its parent.
    assert MessageAllocation.total_message_fees(@m["inputs"]) == 6000
    assert String.to_integer(@m["write"]["distribution"]["totalMessageFees"]) == 6000
    assert MessageAllocation.total_message_fees([]) == 0
  end

  test "Fees.estimate/2 derives totalMessageFees and receipt headroom from allocations" do
    policy = %{
      enabled: true,
      gen_per_time_unit: 1,
      storage_unit_price: 250_000_000,
      receipt_gas_price: 10,
      execution_budget_floor: 7
    }

    base = Fees.estimate(policy)
    d = Fees.estimate(policy, message_allocations: @m["inputs"])

    assert base.total_message_fees == 0
    assert d.total_message_fees == 6000
    assert d.execution_budget_per_round == base.execution_budget_per_round + 10 * 10_000

    explicit = Fees.estimate(policy, message_allocations: @m["inputs"], total_message_fees: 42)
    assert explicit.total_message_fees == 42

    assert Fees.estimate(policy, message_allocations: []) == base
  end

  test "Mode 1 (no allocations) encodes an empty array" do
    params = %{
      sender: "0x" <> String.duplicate("1", 40),
      num_of_initial_validators: 5,
      max_rotations: 3,
      valid_until: 0,
      fees: Fees.new([]),
      tx_calldata: <<>>
    }

    assert Consensus.add_transaction(params) ==
             Consensus.add_transaction(Map.put(params, :message_allocations, []))
  end

  test "invalid allocations are rejected" do
    r = "0x" <> String.duplicate("2", 40)

    assert_raise ArgumentError, ~r/message_type/, fn ->
      MessageAllocation.new(message_type: 2, recipient: r)
    end

    assert_raise ArgumentError, ~r/recipient is required/, fn ->
      MessageAllocation.new(message_type: :external)
    end

    assert_raise ArgumentError, ~r/budget/, fn ->
      MessageAllocation.new(message_type: :external, recipient: r, budget: -1)
    end

    assert_raise ArgumentError, ~r/call_key must be 32 bytes/, fn ->
      MessageAllocation.new(message_type: :external, recipient: r, call_key: <<1>>)
    end
  end
end
