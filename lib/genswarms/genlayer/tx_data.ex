defmodule Genswarms.GenLayer.TxData do
  @moduledoc """
  The `txCalldata` bytes a GenLayer transaction carries, as genlayer-js 2.2.0 builds them:

      call:    RLP([ calldata.encode({"": method, "args": [...], "kwargs": {...}}), leaderOnly ])
      deploy:  RLP([ code, calldata.encode({"args": [...], "kwargs": {...}}), leaderOnly ])

  `leaderOnly` is the single byte `0x00` / `0x01` (genlayer-js passes the JS boolean
  through viem `toHex`, which RLP-encodes as that one byte). Empty `args` / `kwargs` are
  omitted from the call object, exactly as genlayer-js `makeCalldataObject` does.

  The same call bytes are used for writes (inside `addTransaction`) and reads (`gen_call`).
  """

  alias Genswarms.GenLayer.Calldata

  @doc "Write/read payload for `method(args, kwargs)`."
  def call(method, args \\ [], kwargs \\ nil, leader_only \\ false)
      when is_binary(method) and method != "" do
    genvm = Calldata.encode(Calldata.call_object(method, args, kwargs))
    ExRLP.encode([genvm, flag(leader_only)])
  end

  @doc "Deploy payload: contract source (bytes) + constructor args."
  def deploy(code, args \\ [], kwargs \\ nil, leader_only \\ false) when is_binary(code) do
    genvm = Calldata.encode(Calldata.call_object(nil, args, kwargs))
    ExRLP.encode([code, genvm, flag(leader_only)])
  end

  @doc """
  Decode a payload back into `{:call, call_object, leader_only}` or
  `{:deploy, code, call_object, leader_only}`.
  """
  def decode(bin) when is_binary(bin) do
    case ExRLP.decode(bin) do
      [genvm, lo] -> {:call, Calldata.decode!(genvm), lo == <<1>>}
      [code, genvm, lo] -> {:deploy, code, Calldata.decode!(genvm), lo == <<1>>}
      _ -> raise ArgumentError, "not a GenLayer tx payload"
    end
  end

  defp flag(false), do: <<0>>
  defp flag(true), do: <<1>>
end
