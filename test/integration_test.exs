defmodule Genswarms.GenLayer.IntegrationTest do
  # Live, read-only checks against GenLayer Chain Testnet (Bradbury Phase 3). No key.
  #   mix test --only integration
  # gen_call needs a GenLayer node RPC (the public chain RPC does not serve gen_*):
  #   GENLAYER_NODE_RPC=… GENLAYER_READ_CONTRACT=0x… GENLAYER_READ_METHOD=get_status mix test --only integration
  use ExUnit.Case, async: false

  alias Genswarms.GenLayer.{Client, Fees, Network}

  @moduletag :integration
  @moduletag timeout: 120_000

  # A transaction observed on Bradbury Phase 3 (ACCEPTED, leader returned, majority agree).
  @known_tx "0xf1c10a78e62676d45aaada7c360df8def0f3fb022e7eeb472a572d49f20a8d4f"

  setup do
    {:ok, net: Network.profile(:bradbury, genlayer_rpc: System.get_env("GENLAYER_NODE_RPC"))}
  end

  test "status of a known transaction via eth_call", %{net: net} do
    assert {:ok, s} = Client.status(Client.new(net), @known_tx)
    assert s.status in [:accepted, :finalized]
    assert s.execution_result == :finished_with_return
    assert s.result == :majority_agree
    assert s.successful
  end

  test "fee policy, validators per round and calculateRoundFees", %{net: net} do
    assert {:ok, policy} = Fees.read_policy(net.chain_rpc, net.fee_manager)
    assert policy.enabled
    assert {:ok, 5} = Fees.read_validators_per_round(net.chain_rpc, net.fee_manager, 0)
    assert {:ok, 7} = Fees.read_validators_per_round(net.chain_rpc, net.fee_manager, 1)
    d = Fees.estimate(policy)
    assert {:ok, v} = Fees.fee_value(net.chain_rpc, net.fee_manager, d, 5)
    assert v > 0
  end

  test "TransactionManager resolves through AddressManager", %{net: net} do
    assert {:ok, resolved} =
             Network.resolve_transaction_manager(%{net | transaction_manager: nil})

    assert String.downcase(resolved.transaction_manager) ==
             String.downcase(net.transaction_manager)
  end

  @tag :gen_call
  test "gen_call read through a GenLayer node", %{net: net} do
    contract = System.get_env("GENLAYER_READ_CONTRACT")

    if net.genlayer_rpc in [nil, ""] or contract in [nil, ""] do
      IO.puts("skipped: set GENLAYER_NODE_RPC and GENLAYER_READ_CONTRACT")
    else
      method = System.get_env("GENLAYER_READ_METHOD", "get_status")
      assert {:ok, _value} = Client.read(Client.new(net), contract, method)
    end
  end
end
