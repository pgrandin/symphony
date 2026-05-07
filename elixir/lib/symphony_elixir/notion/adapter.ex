defmodule SymphonyElixir.Notion.Adapter do
  @moduledoc """
  Notion-backed tracker adapter. Issues are rows in a Notion database;
  the Status select property is the workflow state.
  """

  @behaviour SymphonyElixir.Tracker

  alias SymphonyElixir.Notion.Client

  def fetch_candidate_issues, do: client().fetch_candidate_issues()
  def fetch_issues_by_states(states), do: client().fetch_issues_by_states(states)
  def fetch_issue_states_by_ids(ids), do: client().fetch_issue_states_by_ids(ids)
  def create_comment(id, body), do: client().create_comment(id, body)
  def update_issue_state(id, state), do: client().update_issue_state(id, state)

  defp client, do: Application.get_env(:symphony_elixir, :notion_client_module, Client)
end
