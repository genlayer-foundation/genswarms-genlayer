defmodule Genswarms.GenLayer.Network do
  @moduledoc """
  A GenLayer deployment: the EVM chain it lives on plus the consensus contracts a client
  talks to. Several deployments share one chain (GenLayer Chain Testnet, chain id 4221)
  and are told apart **only by contract address**.

  Built-in profiles (addresses from genlayer-js 2.2.0 `chains`, cross-checked against the
  GenLayer consensus contracts v0.6.x deployment of Bradbury Phase 3):

    * `:bradbury` — Bradbury Phase 3 (consensus v0.6.0).
    * `:clarke` — Clarke (consensus v0.6.1). No public GenLayer node RPC (`gen_*`) yet.

  `chain_rpc` serves the EVM methods (`eth_*`). `genlayer_rpc` serves `gen_call` and
  other `gen_*` methods; the public chain RPC does **not** (it answers
  "method gen_call does not exist"), so reads need a GenLayer node endpoint.
  """

  @enforce_keys [:name, :chain_id, :chain_rpc, :consensus_main, :consensus_data, :fee_manager]
  defstruct [
    :name,
    :chain_id,
    :chain_rpc,
    :genlayer_rpc,
    :consensus_main,
    :consensus_data,
    :fee_manager,
    :transaction_manager,
    num_of_initial_validators: 5,
    max_rotations: 3
  ]

  @type t :: %__MODULE__{}

  @testnet_rpc "https://rpc.testnet-chain.genlayer.com"

  @profiles %{
    bradbury: %{
      name: :bradbury,
      chain_id: 4_221,
      chain_rpc: @testnet_rpc,
      consensus_main: "0x0f4F0e05475723790E4a2ed0598370783C300926",
      consensus_data: "0x2247b85b7ca7fb1Fea990b4aFAB4328D9c597f28",
      fee_manager: "0x8E8B6194020dB1CbEf9C6c9dcFeE8FfF1e5E33c3",
      transaction_manager: "0x0D0bb0B33A0A781385E148286B0F12F6C085942e"
    },
    clarke: %{
      name: :clarke,
      chain_id: 4_221,
      chain_rpc: @testnet_rpc,
      consensus_main: "0xa44222E0beDaB12329557499ae6E555b1c9D02ee",
      consensus_data: "0x16Ef1E1EF400A7fE0e572445974b95DA17370de9",
      fee_manager: "0xd072dce2439d46C1F972810C6593D744c919b48a",
      # not in the genlayer-js profile; resolve with `resolve_transaction_manager/1`
      transaction_manager: nil
    }
  }

  @doc "A built-in profile, with optional overrides (`genlayer_rpc:`, `chain_rpc:`, …)."
  def profile(name, overrides \\ []) when is_map_key(@profiles, name) do
    struct!(__MODULE__, Map.merge(@profiles[name], Map.new(overrides)))
  end

  @doc "A custom deployment (Studio-like local stacks are not supported: they use `sim_*`)."
  def custom(fields), do: struct!(__MODULE__, Map.new(fields))

  @doc """
  Read the TransactionManager address through ConsensusData → AddressManager when a
  profile does not pin it. `{:ok, network}` | `{:error, _}`.
  """
  def resolve_transaction_manager(%__MODULE__{transaction_manager: tm} = net) when is_binary(tm),
    do: {:ok, net}

  def resolve_transaction_manager(%__MODULE__{} = net) do
    alias Genswarms.Evm.{Abi, Rpc}

    with {:ok, am_hex} <-
           Rpc.call_tx(net.chain_rpc, %{
             to: net.consensus_data,
             data: hex(Abi.encode_call("addressManager", [], []))
           }),
         [am] <- Abi.decode_result([:address], unhex(am_hex)),
         data = hex(Abi.encode_call("getAddress", [:string], ["TransactionManager"])),
         {:ok, tm_hex} <-
           Rpc.call_tx(net.chain_rpc, %{to: "0x" <> Base.encode16(am, case: :lower), data: data}),
         [tm] <- Abi.decode_result([:address], unhex(tm_hex)) do
      {:ok, %{net | transaction_manager: Genswarms.Evm.Address.checksum(tm)}}
    else
      {:error, _} = e -> e
      other -> {:error, {:unexpected, other}}
    end
  end

  defp hex(b), do: "0x" <> Base.encode16(b, case: :lower)
  defp unhex("0x" <> h), do: Base.decode16!(h, case: :mixed)
end
