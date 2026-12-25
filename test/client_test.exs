defmodule Genswarms.GenLayer.ClientTest do
  use ExUnit.Case, async: true
  import Bitwise

  alias Genswarms.GenLayer.{Calldata, Client, Consensus, Fees, Network, Status}

  defmodule StatusRpc do
    # Answers eth_call status reads from a per-test script in the process dictionary.
    def call(_url, "eth_call", [%{to: to, data: "0x" <> data}, "latest"]) do
      sel = String.slice(data, 0, 8)
      send(self(), {:eth_call, to, sel})
      [next | rest] = Process.get({:script, sel}, [0])
      if rest != [], do: Process.put({:script, sel}, rest)
      if next == :err, do: {:error, :boom}, else: {:ok, word(next)}
    end

    def call(_url, "gen_call", [params]) do
      send(self(), {:gen_call, params})
      Process.get(:gen_call_result)
    end

    defp word(n), do: "0x" <> String.pad_leading(Integer.to_string(n, 16), 64, "0")
  end

  @tx "0x" <> String.duplicate("ab", 32)

  defp selector(sig),
    do: sig |> Genswarms.Evm.Keccak.hash_256() |> binary_part(0, 4) |> Base.encode16(case: :lower)

  defp client(net_overrides \\ []) do
    Client.new(Network.profile(:bradbury, net_overrides),
      rpc_mod: StatusRpc,
      sleep_fn: fn _ -> :ok end
    )
  end

  defp script(status, exec, result) do
    Process.put({:script, selector("getStoredTransactionStatus(bytes32)")}, status)
    Process.put({:script, selector("getTxExecutionResult(bytes32)")}, exec)
    Process.put({:script, selector("getResult(bytes32)")}, result)
  end

  test "status/2 maps codes like genlayer-js" do
    script([7], [1], [1])

    assert {:ok,
            %{
              status: :finalized,
              execution_result: :finished_with_return,
              result: :majority_agree,
              lifecycle: %{state: :finalized, outcome: :accepted},
              successful: true
            }} = Client.status(client(), @tx)
  end

  test "status/2 while processing reads only the stored status" do
    script([3], [1], [1])
    c = client()

    assert {:ok,
            %{
              status: :committing,
              execution_result: nil,
              result: nil,
              lifecycle: %{state: :processing, phase: :committing},
              successful: false
            }} = Client.status(c, @tx)

    assert_received {:eth_call, _, sel}
    assert sel == selector("getStoredTransactionStatus(bytes32)")
    refute_received {:eth_call, _, _}
  end

  test "status/2 once decided reads the execution result and result too" do
    script([5], [2], [1])

    assert {:ok,
            %{
              status: :accepted,
              execution_result: :finished_with_error,
              result: :majority_agree,
              lifecycle: %{state: :decided, outcome: :accepted},
              successful: false
            }} = Client.status(client(), @tx)

    tm = Network.profile(:bradbury).transaction_manager

    assert_received {:eth_call, _, _}
    assert_received {:eth_call, ^tm, _}
    assert_received {:eth_call, ^tm, _}
    refute_received {:eth_call, _, _}
  end

  test "status/2 looks up an unpinned TransactionManager once and caches it" do
    # A unique ConsensusData address keeps this test's cache entry its own.
    cd =
      "0x" <>
        (System.unique_integer([:positive])
         |> Integer.to_string(16)
         |> String.pad_leading(40, "0"))

    net = %{Network.profile(:clarke) | consensus_data: cd, transaction_manager: nil}
    c = Client.new(net, rpc_mod: StatusRpc)

    am = 0xAA
    tm = 0xBB
    Process.put({:script, selector("addressManager()")}, [am])
    Process.put({:script, selector("getAddress(string)")}, [tm])
    script([1, 7, 7], [1], [1])

    tm_addr = "0x" <> String.pad_leading("bb", 40, "0")

    # Processing: no lookup at all.
    assert {:ok, %{status: :pending}} = Client.status(c, @tx)
    assert_received {:eth_call, ^cd, _}
    refute_received {:eth_call, _, _}

    # First decided poll: one lookup (2 calls), then the 3 status reads.
    assert {:ok, %{status: :finalized, successful: true}} = Client.status(c, @tx)
    calls = collect_calls()
    assert length(calls) == 5
    assert Enum.count(calls, fn {to, _} -> String.downcase(to) == tm_addr end) == 2

    # Later polls reuse the cached address.
    assert {:ok, %{status: :finalized}} = Client.status(c, @tx)
    assert length(collect_calls()) == 3
    assert {:ok, tm_cached} = Network.transaction_manager(net)
    assert String.downcase(tm_cached) == tm_addr
  end

  defp collect_calls(acc \\ []) do
    receive do
      {:eth_call, to, sel} -> collect_calls([{to, sel} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a tx finalized without a majority is not successful" do
    # seen on Clarke: FINALIZED, leader FINISHED_WITH_RETURN, no majority
    for {code, outcome} <- [{5, :undetermined}, {2, :undetermined}, {3, :validators_timeout}] do
      script([7], [1], [code])

      assert {:ok, %{status: :finalized, successful: false, lifecycle: %{outcome: ^outcome}}} =
               Client.status(client(), @tx)
    end
  end

  test "await_status polls through processing and accepted until finalized, riding out errors" do
    # execution result / result are read only on decided polls (5, 5, 7)
    script([1, 4, :err, 5, 5, 7], [1], [1])
    assert {:ok, %{status: :finalized}} = Client.await_status(client(), @tx, interval_ms: 0)
  end

  test "await_status until: :decided stops at accepted" do
    script([2, 5], [1], [1])

    assert {:ok, %{status: :accepted, lifecycle: %{state: :decided}}} =
             Client.await_status(client(), @tx, until: :decided, interval_ms: 0)
  end

  test "await_status times out with the last observation" do
    script([3], [0], [0])

    assert {:error, {:timeout, {:ok, %{status: :committing}}}} =
             Client.await_status(client(), @tx, interval_ms: 0, timeout_ms: 0)
  end

  test "read/5 sends gen_call to the node RPC and decodes" do
    encoded = Calldata.encode(%{"status" => "ACTIVE", "attempts" => 2})

    Process.put(
      :gen_call_result,
      {:ok, %{"data" => Base.encode16(encoded), "status" => %{"code" => 0}}}
    )

    c = client(genlayer_rpc: "http://node.invalid")

    assert {:ok, %{"status" => "ACTIVE", "attempts" => 2}} =
             Client.read(c, "0x" <> String.duplicate("1", 40), "get_dict")

    assert_received {:gen_call, %{type: "read", transaction_hash_variant: "latest-nonfinal"}}
  end

  test "read/5 without a node RPC is an explicit error" do
    assert {:error, :genlayer_rpc_not_configured} =
             Client.read(client(), "0x" <> String.duplicate("1", 40), "get_dict")
  end

  test "writes need a chain" do
    assert {:error, :read_only_client} =
             Client.write(client(), "k", "0x" <> String.duplicate("1", 40), "m")
  end

  defmodule DroppingSigner do
    # Knows the action when asked first, and has dropped it right after: another program's
    # tx took its nonce.
    use GenServer
    def init(test), do: {:ok, {test, [{:ok, "0xdead", 5}]}}

    def handle_call({:known_tx, _}, _from, {test, [reply | rest]}),
      do: {:reply, reply, {test, rest}}

    def handle_call({:known_tx, _}, _from, {test, []}), do: {:reply, :none, {test, []}}

    def handle_call({:submit, _, params}, _from, {test, l}) do
      send(test, {:submitted, params})
      {:reply, {:error, :unexpected}, {test, l}}
    end
  end

  defmodule NoReceiptRpc do
    def receipt(_rpc, _hash), do: nil
    def gas_price(_rpc), do: 1
    def estimate_gas(_rpc, _tx), do: {:ok, 21_000}
  end

  test "resuming an action the signer drops meanwhile never submits an empty transaction" do
    {:ok, signer} = GenServer.start_link(DroppingSigner, self())

    chain =
      Genswarms.Evm.Chain.new(
        rpc: "fake",
        chain_id: 1,
        signer: signer,
        sender: "0x" <> String.duplicate("2", 40),
        rpc_mod: NoReceiptRpc,
        receipt_timeout_ms: 5
      )

    c = Client.new(Network.profile(:bradbury), rpc_mod: StatusRpc, chain: chain)

    assert {:error, {:receipt_timeout, :receipt}} =
             Client.write(c, "k", "0x" <> String.duplicate("1", 40), "m")

    refute_received {:submitted, _}
  end

  describe "Consensus.tx_from_receipt/2" do
    @cm "0x0f4F0e05475723790E4a2ed0598370783C300926"
    @id "0x" <> String.duplicate("ab", 32)
    @rcpt_topic "0x" <> String.duplicate("00", 12) <> String.duplicate("cd", 20)

    test "NewTransaction from consensus main wins" do
      r = %{
        "logs" => [
          %{
            "address" => "0x" <> String.duplicate("9", 40),
            "topics" => [
              Consensus.new_transaction_topic(),
              "0x" <> String.duplicate("ee", 32),
              @rcpt_topic
            ]
          },
          %{
            "address" => String.downcase(@cm),
            "topics" => [Consensus.created_transaction_topic(), @id]
          },
          %{
            "address" => @cm,
            "topics" => [Consensus.new_transaction_topic(), @id, @rcpt_topic, @rcpt_topic]
          }
        ]
      }

      assert {:ok, %{tx_id: @id, recipient: rcpt}} = Consensus.tx_from_receipt(r, @cm)
      assert String.downcase(rcpt) == "0x" <> String.duplicate("cd", 20)
    end

    test "CreatedTransaction alone gives the id without a recipient" do
      r = %{
        "logs" => [%{"address" => @cm, "topics" => [Consensus.created_transaction_topic(), @id]}]
      }

      assert {:ok, %{tx_id: @id, recipient: nil}} = Consensus.tx_from_receipt(r, @cm)
    end

    test "no event, or events from another contract, is an error" do
      r = %{
        "logs" => [
          %{
            "address" => "0x" <> String.duplicate("9", 40),
            "topics" => [Consensus.created_transaction_topic(), @id]
          }
        ]
      }

      assert {:error, :no_transaction_event} = Consensus.tx_from_receipt(r, @cm)
    end

    test "topic hashes" do
      assert Consensus.new_transaction_topic() ==
               "0xdab9102861c7483a187584d6371d88316f005af507982ccf95c110879f3ed5a5"
    end
  end

  describe "Fees" do
    test "estimate/2 follows genlayer-js defaults" do
      policy = %{
        enabled: true,
        gen_per_time_unit: 1,
        storage_unit_price: 250_000_000,
        receipt_gas_price: 10,
        execution_budget_floor: 7
      }

      d = Fees.estimate(policy)
      assert d.leader_timeunits_allocation == 100
      assert d.validator_timeunits_allocation == 200
      assert d.rotations == [3]
      assert d.execution_budget_per_round == 1_000_000_000
      assert d.max_price_gen_per_time_unit == 2
      assert d.storage_fee_max_gas_price == 300_000_000
      assert d.receipt_fee_max_gas_price == 12

      d2 = Fees.estimate(policy, appeal_rounds: 2, max_rotations: 1)
      assert d2.rotations == [1, 1, 1]
    end

    test "fee-disabled policy needs no deposit" do
      d =
        Fees.estimate(%{
          enabled: false,
          gen_per_time_unit: 0,
          storage_unit_price: 0,
          receipt_gas_price: 0,
          execution_budget_floor: 0
        })

      refute Fees.requires_deposit?(d)
      assert {:ok, 0} = Fees.fee_value("http://unused.invalid", "0x0", d, 5)
    end

    test "validators per round" do
      assert Enum.map(0..3, &Fees.validators_per_round/1) == [5, 7, 11, 13]
    end
  end

  describe "Status" do
    test "lifecycle and success" do
      assert Status.lifecycle(:proposing) == %{state: :processing, phase: :proposing}

      assert Status.lifecycle(:finalized, :majority_timeout) == %{
               state: :finalized,
               outcome: :validators_timeout
             }

      assert Status.lifecycle(:finalized, :no_majority) == %{
               state: :finalized,
               outcome: :undetermined
             }

      refute Status.successful?(:accepted, :finished_with_error)
      assert Status.decided?(:leader_timeout)
      refute Status.final?(:accepted)
      assert Status.wire_name(:appeal_revealing) == "APPEAL_REVEALING"
    end
  end

  describe "Calldata edge cases" do
    test "rejects floats and duplicate keys (atom vs string)" do
      assert_raise ArgumentError, fn -> Calldata.encode(1.5) end
      assert_raise ArgumentError, fn -> Calldata.encode(%{"a" => 1, a: 2}) end
    end

    test "decode rejects trailing and truncated input" do
      assert {:error, :trailing_bytes} = Calldata.decode(<<0, 0>>)
      assert {:error, _} = Calldata.decode(<<0x80>>)
      assert {:error, _} = Calldata.decode(<<4 ||| 5 <<< 3, "ab">>)
    end
  end
end
