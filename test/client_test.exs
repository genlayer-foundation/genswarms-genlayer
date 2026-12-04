defmodule Genswarms.GenLayer.ClientTest do
  use ExUnit.Case, async: true
  import Bitwise

  alias Genswarms.GenLayer.{Calldata, Client, Consensus, Fees, Network, Status}

  defmodule StatusRpc do
    # Answers eth_call status reads from a per-test script in the process dictionary.
    def call(_url, "eth_call", [%{data: "0x" <> data}, "latest"]) do
      sel = String.slice(data, 0, 8)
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

  test "await_status polls through processing and accepted until finalized, riding out errors" do
    script([1, 4, :err, 5, 5, 7], [0, 0, 1, 1, 1], [0, 0, 1, 1, 1])
    assert {:ok, %{status: :finalized}} = Client.await_status(client(), @tx, interval_ms: 0)
  end

  test "await_status until: :decided stops at accepted" do
    script([2, 5], [0, 1], [0, 1])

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
