defmodule Genswarms.GenLayer.Client do
  @moduledoc """
  GenLayer transactions from Elixir, on top of `genswarms-evm`.

  A GenLayer write or deploy **is an EVM transaction**: a payable call to
  `ConsensusMain.addTransaction(params)` on the GenLayer chain, sent through a
  `Genswarms.Evm.Signer` (nonce authority + durable action-key ledger), so the same
  idempotency rules apply: one `action_key` → at most one `addTransaction`, across
  retries and restarts. The GenLayer tx id comes from the EVM receipt's
  `NewTransaction` / `CreatedTransaction` event; consensus then runs on its own and
  `await_status/3` polls the consensus contracts until the tx is `FINALIZED`.

      net = Genswarms.GenLayer.Network.profile(:bradbury, genlayer_rpc: node_url)
      chain = Genswarms.Evm.Chain.new(rpc: net.chain_rpc, chain_id: net.chain_id, signer: signer)
      client = Genswarms.GenLayer.Client.new(net, chain: chain)

      {:ok, %{tx_id: id}} = Client.write(client, "job-7:resolve:1", oracle, "resolve_with_attempt", [url, "1"])
      {:ok, %{status: :finalized, lifecycle: %{outcome: :accepted}}} = Client.await_status(client, id)
      {:ok, dict} = Client.read(client, oracle, "get_dict")

  Reads (`gen_call`) need `network.genlayer_rpc`, a GenLayer node endpoint; status reads
  use plain `eth_call` on `network.chain_rpc` and need no key and no node.
  """

  alias Genswarms.Evm.{Chain, Rpc, Signer}
  alias Genswarms.GenLayer.{Calldata, Consensus, Fees, MessageAllocation, Network, Status, TxData}

  @enforce_keys [:network]
  defstruct [:network, :chain, rpc_mod: Rpc, sleep_fn: &Process.sleep/1, now_fn: nil]

  @default_valid_for_s 3_600
  @default_poll_ms 3_000
  @default_timeout_ms 30 * 60_000

  def new(%Network{} = network, opts \\ []) do
    struct!(__MODULE__, Keyword.put(opts, :network, network))
  end

  # ── writes ───────────────────────────────────────────────────────────────────

  @doc """
  Send `method(args)` to the intelligent contract at `address` through consensus.

  Options: `:kwargs`, `:leader_only` (false), `:value` (user value, wei), `:fees`
  (`%{distribution: %Fees{}, fee_value: wei}`; default: estimated from the live fee
  policy like genlayer-js), `:fee_opts` (passed to `Fees.estimate/2`), `:valid_until`
  (unix seconds, default now + 1h), `:gas` (EVM gas; default estimated),
  `:num_of_initial_validators`, `:max_rotations` (network defaults),
  `:message_allocations` (explicit per-message budgets, see
  `Genswarms.GenLayer.MessageAllocation`; default `[]`, the shared Mode 1 pool). When fees
  are estimated, the allocations also set `total_message_fees`; with an explicit `:fees`
  distribution the caller sets `total_message_fees` itself, as with genlayer-js.

  Returns `{:ok, %{tx_id, recipient, evm_hash, receipt}}` | `{:error, reason}`.
  Re-calling with the same `action_key` never sends a second `addTransaction`: it
  returns the original one (and its tx id) instead.
  """
  def write(%__MODULE__{} = c, action_key, address, method, args \\ [], opts \\ []) do
    tx_calldata = TxData.call(method, args, opts[:kwargs], Keyword.get(opts, :leader_only, false))
    submit(c, action_key, address, tx_calldata, opts)
  end

  @doc """
  Deploy an intelligent contract (`code` is its source, as bytes). Same options as
  `write/6`. Returns `{:ok, %{tx_id, contract_address, evm_hash, receipt}}`;
  `contract_address` comes from the `NewTransaction` event and is `nil` when the chain
  only emitted `CreatedTransaction` (tx not yet ready to activate).
  """
  def deploy(%__MODULE__{} = c, action_key, code, args \\ [], opts \\ []) do
    tx_calldata = TxData.deploy(code, args, opts[:kwargs], Keyword.get(opts, :leader_only, false))

    with {:ok, res} <- submit(c, action_key, nil, tx_calldata, opts) do
      {:ok, res |> Map.put(:contract_address, res.recipient) |> Map.delete(:recipient)}
    end
  end

  defp submit(
         %__MODULE__{chain: %Chain{} = chain, network: net} = c,
         action_key,
         recipient,
         tx_calldata,
         opts
       ) do
    with {:ok, %{hash: hash, receipt: receipt}} <-
           send_or_resume(c, action_key, recipient, tx_calldata, opts),
         {:ok, %{tx_id: tx_id, recipient: rcpt}} <-
           Consensus.tx_from_receipt(receipt, net.consensus_main) do
      {:ok, %{tx_id: tx_id, recipient: rcpt, evm_hash: hash, receipt: receipt}}
    end
  end

  defp submit(%__MODULE__{chain: nil}, _, _, _, _), do: {:error, :read_only_client}

  # A known action is already signed and recorded: only wait for it (no fee reads, no
  # submit). The signer may meanwhile find that its nonce went to another program and drop
  # it; then this times out, and the next call builds and sends the transaction again.
  defp send_or_resume(%__MODULE__{chain: chain} = c, action_key, recipient, tx_calldata, opts) do
    case Signer.known_tx(chain.signer, action_key) do
      {:ok, hash, _nonce} ->
        with {:ok, receipt} <- Chain.await_tx(chain, action_key, hash),
             do: {:ok, %{hash: hash, receipt: receipt}}

      :none ->
        with {:ok, evm_data, value} <- build(c, recipient, tx_calldata, opts) do
          Chain.send(chain, action_key, c.network.consensus_main, evm_data,
            value: value,
            gas: opts[:gas]
          )
        end
    end
  end

  defp build(%__MODULE__{chain: chain, network: net} = c, recipient, tx_calldata, opts) do
    user_value = Keyword.get(opts, :value, 0)
    validators = Keyword.get(opts, :num_of_initial_validators, net.num_of_initial_validators)
    max_rotations = Keyword.get(opts, :max_rotations, net.max_rotations)
    allocations = opts |> Keyword.get(:message_allocations) |> MessageAllocation.normalize()

    with {:ok, fees, fee_value} <- fees(c, opts, validators, max_rotations, allocations) do
      data =
        Consensus.add_transaction(%{
          sender: chain.sender,
          recipient: recipient,
          num_of_initial_validators: validators,
          max_rotations: max_rotations,
          valid_until:
            Keyword.get_lazy(opts, :valid_until, fn -> now_s(c) + @default_valid_for_s end),
          user_value: user_value,
          fees: fees,
          tx_calldata: tx_calldata,
          message_allocations: allocations
        })

      {:ok, data, user_value + fee_value}
    end
  end

  defp fees(c, opts, validators, max_rotations, allocations) do
    case Keyword.get(opts, :fees) do
      %{distribution: %Fees{} = d, fee_value: v} when is_integer(v) ->
        {:ok, d, v}

      %{distribution: %Fees{} = d} ->
        with {:ok, v} <- Fees.fee_value(c.network.chain_rpc, c.network.fee_manager, d, validators),
             do: {:ok, d, v}

      nil ->
        fee_opts =
          Keyword.merge(
            [max_rotations: max_rotations, message_allocations: allocations],
            Keyword.get(opts, :fee_opts, [])
          )

        with {:ok, policy} <- Fees.read_policy(c.network.chain_rpc, c.network.fee_manager),
             d = Fees.estimate(policy, fee_opts),
             {:ok, v} <- Fees.fee_value(c.network.chain_rpc, c.network.fee_manager, d, validators) do
          {:ok, d, v}
        end
    end
  end

  # ── reads ────────────────────────────────────────────────────────────────────

  @doc """
  Read-only call (`gen_call`, `type: "read"`) against the GenLayer node RPC. Returns the
  decoded value (`Genswarms.GenLayer.Calldata` mapping).

  Options: `:kwargs`, `:from` (default zero address), `:leader_only` (false),
  `:variant` (`"latest-nonfinal"` default, as genlayer-js; `"latest-final"` reads only
  finalized state), `:raw` (return the undecoded bytes).
  """
  def read(%__MODULE__{network: net} = c, address, method, args \\ [], opts \\ []) do
    if net.genlayer_rpc in [nil, ""] do
      {:error, :genlayer_rpc_not_configured}
    else
      params = gen_call_params(address, method, args, opts)

      with {:ok, result} <- c.rpc_mod.call(net.genlayer_rpc, "gen_call", [params]),
           {:ok, bytes} <- gen_call_bytes(result) do
        if opts[:raw], do: {:ok, bytes}, else: Calldata.decode(bytes)
      end
    end
  end

  @doc "The exact `gen_call` params genlayer-js `readContract` sends."
  def gen_call_params(address, method, args \\ [], opts \\ []) do
    data = TxData.call(method, args, opts[:kwargs], Keyword.get(opts, :leader_only, false))

    %{
      type: "read",
      to: address,
      from: Keyword.get(opts, :from, Consensus.zero_address()),
      data: "0x" <> Base.encode16(data, case: :lower),
      transaction_hash_variant: Keyword.get(opts, :variant, "latest-nonfinal")
    }
  end

  @doc false
  def gen_call_bytes(result) when is_binary(result), do: unhex(result)

  def gen_call_bytes(%{"status" => %{"code" => code} = status}) when code != 0,
    do: {:error, {:gen_call_failed, status["message"]}}

  def gen_call_bytes(%{"data" => data}) when is_binary(data), do: unhex(data)
  def gen_call_bytes(other), do: {:error, {:unexpected_gen_call_result, other}}

  defp unhex("0x" <> h), do: unhex(h)

  defp unhex(h) do
    case Base.decode16(h, case: :mixed) do
      {:ok, b} -> {:ok, b}
      :error -> {:error, :bad_hex}
    end
  end

  # ── status ───────────────────────────────────────────────────────────────────

  @doc """
  Current consensus state of a GenLayer tx (plain `eth_call`s, no key, no node):

      {:ok, %{status: :finalized, execution_result: :finished_with_return,
              result: :majority_agree, lifecycle: %{state: :finalized, outcome: :accepted},
              successful: true}}

  While the tx is still processing (not `Status.decided?/1`), only the stored status is
  read (one `eth_call`): `execution_result` and `result` are `nil` and `successful` is
  `false`. Once it is decided, the TransactionManager's execution result and round result
  are read too (three `eth_call`s). A network without a pinned TransactionManager looks it
  up once (`Network.transaction_manager/2`, cached).
  """
  def status(%__MODULE__{network: net} = c, tx_id) do
    with {:ok, s} <- uint8(c, net.consensus_data, "getStoredTransactionStatus", tx_id) do
      status = Status.status_name(s)

      if Status.decided?(status) do
        decided_status(c, tx_id, status)
      else
        {:ok,
         %{
           status: status,
           execution_result: nil,
           result: nil,
           lifecycle: Status.lifecycle(status),
           successful: false
         }}
      end
    end
  end

  defp decided_status(%__MODULE__{network: net} = c, tx_id, status) do
    with {:ok, tm} <- Network.transaction_manager(net, rpc_mod: c.rpc_mod),
         {:ok, e} <- uint8(c, tm, "getTxExecutionResult", tx_id),
         {:ok, r} <- uint8(c, tm, "getResult", tx_id) do
      exec = Status.execution_result_name(e)
      result = Status.result_name(r)

      {:ok,
       %{
         status: status,
         execution_result: exec,
         result: result,
         lifecycle: Status.lifecycle(status, result),
         successful: Status.successful?(status, exec, result)
       }}
    end
  end

  @doc """
  Poll `status/2` until the tx is `FINALIZED` (or `CANCELED`). Options: `:until`
  (`:finalized` default, or `:decided`), `:interval_ms` (3_000), `:timeout_ms` (30 min).
  Transient read errors are retried until the deadline.
  Returns `{:ok, status_map}` | `{:error, {:timeout, last_status_or_error}}`.
  """
  def await_status(%__MODULE__{} = c, tx_id, opts \\ []) do
    until = Keyword.get(opts, :until, :finalized)
    interval = Keyword.get(opts, :interval_ms, @default_poll_ms)

    deadline =
      System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    poll(c, tx_id, until, interval, deadline)
  end

  defp poll(c, tx_id, until, interval, deadline) do
    current = status(c, tx_id)

    reached? =
      case current do
        {:ok, %{status: s}} when until == :finalized -> Status.final?(s)
        {:ok, %{status: s}} when until == :decided -> Status.decided?(s)
        _ -> false
      end

    cond do
      reached? ->
        current

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, {:timeout, current}}

      true ->
        c.sleep_fn.(interval)
        poll(c, tx_id, until, interval, deadline)
    end
  end

  defp uint8(c, to, fun, tx_id) do
    data = "0x" <> Base.encode16(Consensus.tx_view(fun, tx_id), case: :lower)

    case c.rpc_mod.call(c.network.chain_rpc, "eth_call", [%{to: to, data: data}, "latest"]) do
      {:ok, "0x" <> hex} when byte_size(hex) == 64 -> {:ok, String.to_integer(hex, 16)}
      {:ok, other} -> {:error, {:unexpected_status_word, fun, other}}
      {:error, _} = e -> e
    end
  end

  defp now_s(%__MODULE__{now_fn: f}) when is_function(f, 0), do: f.()
  defp now_s(_), do: System.os_time(:second)
end
