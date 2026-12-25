defmodule Genswarms.GenLayer.Status do
  @moduledoc """
  GenLayer transaction status codes and their meaning, mapped exactly as genlayer-js
  2.2.0 does (`transactionsStatusNumberToName`, `transactionLifecycleFromStoredStatus`,
  `isSuccessful`). Codes are the `ITransactions` enums of the
  GenLayer consensus contracts v0.6.x.

  Only `FINALIZED` is irreversible: `ACCEPTED` and `UNDETERMINED` can still be appealed
  and overturned. A keeper that settles money waits for `FINALIZED`.
  """

  @statuses %{
    0 => :uninitialized,
    1 => :pending,
    2 => :proposing,
    3 => :committing,
    4 => :revealing,
    5 => :accepted,
    6 => :undetermined,
    7 => :finalized,
    8 => :canceled,
    9 => :appeal_revealing,
    10 => :appeal_committing,
    11 => :validators_timeout,
    12 => :leader_timeout,
    13 => :leader_revealing
  }

  # TransactionManager.getTxExecutionResult — the leader's execution result (VoteType).
  @execution_results %{
    0 => :not_voted,
    1 => :finished_with_return,
    2 => :finished_with_error,
    3 => :timeout,
    4 => :nondet_disagree,
    5 => :deterministic_violation
  }

  # TransactionManager.getResult — the round's consensus outcome (ResultType).
  @results %{
    0 => :idle,
    1 => :majority_agree,
    2 => :majority_disagree,
    3 => :majority_timeout,
    4 => :deterministic_violation,
    5 => :no_majority
  }

  @decided [:accepted, :undetermined, :leader_timeout, :validators_timeout, :canceled, :finalized]

  def status_name(code) when is_map_key(@statuses, code), do: @statuses[code]

  def status_name(code),
    do: raise(ArgumentError, "unknown stored transaction status: #{inspect(code)}")

  def execution_result_name(code), do: Map.fetch!(@execution_results, code)
  def result_name(code), do: Map.fetch!(@results, code)

  @doc "Upper-case wire name, as genlayer-js prints it (`:appeal_revealing` → `\"APPEAL_REVEALING\"`)."
  def wire_name(atom) when is_atom(atom), do: atom |> Atom.to_string() |> String.upcase()

  @doc "A decision has materialized (may still be appealed unless finalized)."
  def decided?(status), do: status in @decided

  def final?(status), do: status in [:finalized, :canceled]

  @doc """
  genlayer-js `transactionLifecycleFromStoredStatus`:
  `%{state: :processing, phase: atom}` | `%{state: :decided, outcome: atom}` |
  `%{state: :finalized, outcome: atom | nil}` | `%{state: :canceled}`.
  """
  def lifecycle(status, result \\ nil)

  def lifecycle(status, _result)
      when status in [
             :uninitialized,
             :pending,
             :proposing,
             :committing,
             :revealing,
             :appeal_revealing,
             :appeal_committing,
             :leader_revealing
           ],
      do: %{state: :processing, phase: status}

  def lifecycle(:accepted, _), do: %{state: :decided, outcome: :accepted}
  def lifecycle(:undetermined, _), do: %{state: :decided, outcome: :undetermined}
  def lifecycle(:validators_timeout, _), do: %{state: :decided, outcome: :validators_timeout}
  def lifecycle(:leader_timeout, _), do: %{state: :decided, outcome: :leader_timeout}
  def lifecycle(:canceled, _), do: %{state: :canceled}
  def lifecycle(:finalized, result), do: %{state: :finalized, outcome: finalized_outcome(result)}

  defp finalized_outcome(:majority_agree), do: :accepted
  defp finalized_outcome(:majority_timeout), do: :validators_timeout

  defp finalized_outcome(r)
       when r in [:majority_disagree, :deterministic_violation, :no_majority],
       do: :undetermined

  defp finalized_outcome(_), do: nil

  @doc "genlayer-js `isSuccessful`: ACCEPTED or FINALIZED, and the leader finished with a return."
  def successful?(status, execution_result),
    do: status in [:accepted, :finalized] and execution_result == :finished_with_return

  @doc """
  `successful?/2`, and the validators agreed. A tx that never got a majority (undetermined,
  validators timeout) also ends up `FINALIZED` with the leader's `FINISHED_WITH_RETURN`, but
  its state changes were not applied: only the round result tells the two apart.
  """
  def successful?(status, execution_result, result),
    do:
      successful?(status, execution_result) and
        lifecycle(status, result)[:outcome] == :accepted
end
