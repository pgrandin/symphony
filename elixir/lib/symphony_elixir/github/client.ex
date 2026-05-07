defmodule SymphonyElixir.GitHub.Client do
  @moduledoc """
  GitHub client that uses the Project V2 board as the source of truth for issue state.

  Issue state = the project's Status column value. Symphony reads and writes project
  item status directly, so the kanban board always reflects reality without any sync.
  """

  require Logger
  alias SymphonyElixir.{Config, Linear.Issue}

  @base_url "https://api.github.com"
  @graphql_url "https://api.github.com/graphql"
  @max_error_body_log_bytes 1_000

  # ---------------------------------------------------------------------------
  # Tracker callbacks
  # ---------------------------------------------------------------------------

  @spec fetch_candidate_issues() :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_candidate_issues do
    tracker = Config.settings!().tracker

    with :ok <- check_config(tracker),
         {:ok, assignee_filter} <- routing_assignee_filter(tracker) do
      fetch_project_issues_by_status(tracker, tracker.active_states, assignee_filter)
    end
  end

  @spec fetch_issues_by_states([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_states(state_names) when is_list(state_names) do
    normalized = state_names |> Enum.map(&String.downcase/1) |> Enum.uniq()

    if normalized == [] do
      {:ok, []}
    else
      tracker = Config.settings!().tracker

      with :ok <- check_config(tracker) do
        {closed_states, status_states} = Enum.split_with(normalized, &(&1 == "closed"))

        closed_issues =
          if closed_states != [] do
            case fetch_closed_issues(tracker) do
              {:ok, issues} -> issues
              _ -> []
            end
          else
            []
          end

        project_issues =
          if status_states != [] do
            original_states = Enum.filter(state_names, fn s -> String.downcase(s) != "closed" end)

            case fetch_project_issues_by_status(tracker, original_states, nil) do
              {:ok, issues} -> issues
              _ -> []
            end
          else
            []
          end

        {:ok, closed_issues ++ project_issues}
      end
    end
  end

  @spec fetch_issue_states_by_ids([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issue_states_by_ids(issue_ids) when is_list(issue_ids) do
    ids = Enum.uniq(issue_ids)

    if ids == [] do
      {:ok, []}
    else
      tracker = Config.settings!().tracker

      with :ok <- check_config(tracker) do
        [owner, repo] = String.split(tracker.project_slug, "/", parts: 2)

        issues =
          Enum.map(ids, fn id ->
            case fetch_issue_with_project_status(owner, repo, tracker.project_number, id) do
              {:ok, issue} -> issue
              _ -> nil
            end
          end)
          |> Enum.reject(&is_nil/1)

        {:ok, issues}
      end
    end
  end

  @spec create_comment(String.t(), String.t()) :: :ok | {:error, term()}
  def create_comment(issue_id, body) when is_binary(issue_id) and is_binary(body) do
    repo = Config.settings!().tracker.project_slug

    case rest(:post, "/repos/#{repo}/issues/#{issue_id}/comments", %{body: body}) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @spec update_issue_state(String.t(), String.t()) :: :ok | {:error, term()}
  def update_issue_state(issue_id, state_name) when is_binary(issue_id) and is_binary(state_name) do
    tracker = Config.settings!().tracker
    [owner, repo] = String.split(tracker.project_slug, "/", parts: 2)
    terminal_states = tracker.terminal_states
    normalized = String.downcase(String.trim(state_name))

    if terminal_state?(normalized, terminal_states) do
      with {:ok, _} <- rest(:patch, "/repos/#{owner}/#{repo}/issues/#{issue_id}", %{state: "closed"}),
           :ok <- update_project_item_status(owner, tracker.project_number, issue_id, "Done") do
        :ok
      end
    else
      update_project_item_status(owner, tracker.project_number, issue_id, state_name)
    end
  end

  # ---------------------------------------------------------------------------
  # REST helper (used by adapter for comments, and by dynamic tool)
  # ---------------------------------------------------------------------------

  @spec rest(atom(), String.t(), map() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def rest(method, path, body \\ nil, opts \\ []) do
    request_fun = Keyword.get(opts, :request_fun)

    with {:ok, headers} <- api_headers() do
      url = @base_url <> path
      req_opts = [headers: headers, connect_options: [timeout: 30_000]]
      req_opts = if body != nil, do: Keyword.put(req_opts, :json, body), else: req_opts

      result =
        if request_fun,
          do: request_fun.(method, url, req_opts),
          else: apply(Req, method, [url, req_opts])

      case result do
        {:ok, %{status: status} = response} when status in 200..299 ->
          {:ok, %{status: status, body: response.body}}

        {:ok, response} ->
          Logger.error(
            "GitHub API request failed method=#{method} path=#{path} status=#{response.status}" <>
              error_context(response.body)
          )

          {:error, {:github_api_status, response.status}}

        {:error, reason} ->
          Logger.error("GitHub API request failed method=#{method} path=#{path}: #{inspect(reason)}")
          {:error, {:github_api_request, reason}}
      end
    end
  end

  @spec graphql_raw(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def graphql_raw(query, variables \\ %{}) when is_binary(query) do
    graphql(query, variables)
  end

  # ---------------------------------------------------------------------------
  # Private — project GraphQL queries
  # ---------------------------------------------------------------------------

  defp fetch_project_issues_by_status(tracker, status_names, assignee_filter) do
    [owner, _repo] = String.split(tracker.project_slug, "/", parts: 2)
    active_lower = Enum.map(status_names, &String.downcase/1) |> MapSet.new()

    with {:ok, items} <- fetch_all_project_items(owner, tracker.project_number) do
      issues =
        items
        |> Enum.filter(fn item ->
          status = item_status(item)
          status && MapSet.member?(active_lower, String.downcase(status))
        end)
        |> Enum.map(&normalize_project_item(&1, assignee_filter))
        |> Enum.reject(&is_nil/1)

      {:ok, issues}
    end
  end

  defp fetch_all_project_items(owner, project_number, after_cursor \\ nil, acc \\ []) do
    query = """
    query($owner: String!, $projectNumber: Int!, $first: Int!, $after: String) {
      user(login: $owner) {
        projectV2(number: $projectNumber) {
          items(first: $first, after: $after) {
            nodes {
              id
              content {
                ... on Issue {
                  number title body state url
                  createdAt updatedAt
                  assignees(first: 1) { nodes { login } }
                  labels(first: 10) { nodes { name } }
                }
              }
              fieldValues(first: 20) {
                nodes {
                  ... on ProjectV2ItemFieldSingleSelectValue {
                    name
                    field { ... on ProjectV2SingleSelectField { name } }
                  }
                }
              }
            }
            pageInfo { hasNextPage endCursor }
          }
        }
      }
    }
    """

    variables = %{owner: owner, projectNumber: project_number, first: 100, after: after_cursor}

    case graphql(query, variables) do
      {:ok, %{"data" => %{"user" => %{"projectV2" => %{"items" => %{"nodes" => nodes, "pageInfo" => page_info}}}}}} ->
        updated_acc = acc ++ nodes

        if page_info["hasNextPage"] do
          fetch_all_project_items(owner, project_number, page_info["endCursor"], updated_acc)
        else
          {:ok, updated_acc}
        end

      {:ok, body} ->
        {:error, {:github_graphql_unexpected, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_issue_with_project_status(owner, repo, project_number, issue_number) do
    query = """
    query($owner: String!, $repo: String!, $issueNumber: Int!) {
      repository(owner: $owner, name: $repo) {
        issue(number: $issueNumber) {
          number title body state url
          createdAt updatedAt
          assignees(first: 1) { nodes { login } }
          labels(first: 10) { nodes { name } }
          projectItems(first: 10) {
            nodes {
              id
              project { number }
              fieldValues(first: 20) {
                nodes {
                  ... on ProjectV2ItemFieldSingleSelectValue {
                    name
                    field { ... on ProjectV2SingleSelectField { name } }
                  }
                }
              }
            }
          }
        }
      }
    }
    """

    case graphql(query, %{owner: owner, repo: repo, issueNumber: String.to_integer(issue_number)}) do
      {:ok, %{"data" => %{"repository" => %{"issue" => issue_data}}}} when is_map(issue_data) ->
        project_item =
          get_in(issue_data, ["projectItems", "nodes"])
          |> Enum.find(fn item -> item["project"]["number"] == project_number end)

        state =
          if project_item do
            project_item_status_from_field_values(get_in(project_item, ["fieldValues", "nodes"]) || [])
          else
            if issue_data["state"] == "closed", do: "closed", else: "open"
          end

        issue = %Issue{
          id: to_string(issue_data["number"]),
          identifier: "##{issue_data["number"]}",
          title: issue_data["title"],
          description: issue_data["body"],
          priority: nil,
          state: state,
          branch_name: nil,
          url: issue_data["url"],
          assignee_id: get_in(issue_data, ["assignees", "nodes", Access.at(0), "login"]),
          blocked_by: [],
          labels: extract_labels(issue_data),
          assigned_to_worker: true,
          created_at: parse_datetime(issue_data["createdAt"]),
          updated_at: parse_datetime(issue_data["updatedAt"])
        }

        {:ok, issue}

      {:ok, _} ->
        {:error, :issue_not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_closed_issues(tracker) do
    [_owner, _repo] = String.split(tracker.project_slug, "/", parts: 2)

    case rest(:get, "/repos/#{tracker.project_slug}/issues?state=closed&per_page=100") do
      {:ok, %{body: issues}} when is_list(issues) ->
        result =
          issues
          |> Enum.reject(&Map.has_key?(&1, "pull_request"))
          |> Enum.map(fn issue ->
            %Issue{
              id: to_string(issue["number"]),
              identifier: "##{issue["number"]}",
              title: issue["title"],
              description: issue["body"],
              priority: nil,
              state: "closed",
              branch_name: nil,
              url: issue["html_url"],
              assignee_id: get_in(issue, ["assignee", "login"]),
              blocked_by: [],
              labels: extract_labels(issue),
              assigned_to_worker: true,
              created_at: parse_datetime(issue["created_at"]),
              updated_at: parse_datetime(issue["updated_at"])
            }
          end)

        {:ok, result}

      error ->
        error
    end
  end

  defp update_project_item_status(owner, project_number, issue_id, status_name) do
    with {:ok, {project_id, field_id, option_id}} <-
           resolve_project_status_option(owner, project_number, status_name),
         {:ok, item_id} <- find_project_item_id(owner, project_number, issue_id) do
      mutation = """
      mutation($projectId: ID!, $itemId: ID!, $fieldId: ID!, $optionId: String!) {
        updateProjectV2ItemFieldValue(input: {
          projectId: $projectId
          itemId: $itemId
          fieldId: $fieldId
          value: { singleSelectOptionId: $optionId }
        }) { projectV2Item { id } }
      }
      """

      case graphql(mutation, %{
             projectId: project_id,
             itemId: item_id,
             fieldId: field_id,
             optionId: option_id
           }) do
        {:ok, %{"data" => %{"updateProjectV2ItemFieldValue" => %{"projectV2Item" => %{"id" => _}}}}} ->
          :ok

        {:ok, body} ->
          {:error, {:project_update_failed, body}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp resolve_project_status_option(owner, project_number, status_name) do
    query = """
    query($owner: String!, $projectNumber: Int!) {
      user(login: $owner) {
        projectV2(number: $projectNumber) {
          id
          fields(first: 20) {
            nodes {
              ... on ProjectV2SingleSelectField {
                id name
                options { id name }
              }
            }
          }
        }
      }
    }
    """

    case graphql(query, %{owner: owner, projectNumber: project_number}) do
      {:ok, %{"data" => %{"user" => %{"projectV2" => project}}}} ->
        project_id = project["id"]
        status_field = Enum.find(project["fields"]["nodes"], fn f -> f["name"] == "Status" end)

        if status_field do
          option =
            Enum.find(status_field["options"], fn o ->
              String.downcase(o["name"]) == String.downcase(status_name)
            end)

          if option do
            {:ok, {project_id, status_field["id"], option["id"]}}
          else
            {:error, {:project_status_option_not_found, status_name}}
          end
        else
          {:error, :project_status_field_not_found}
        end

      {:ok, body} ->
        {:error, {:github_graphql_unexpected, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp find_project_item_id(owner, project_number, issue_number) do
    with {:ok, items} <- fetch_all_project_items(owner, project_number) do
      item =
        Enum.find(items, fn item ->
          get_in(item, ["content", "number"]) == String.to_integer(issue_number)
        end)

      if item do
        {:ok, item["id"]}
      else
        {:error, {:project_item_not_found, issue_number}}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Private — helpers
  # ---------------------------------------------------------------------------

  defp item_status(item) do
    field_values = get_in(item, ["fieldValues", "nodes"]) || []
    project_item_status_from_field_values(field_values)
  end

  defp project_item_status_from_field_values(field_values) do
    field_values
    |> Enum.find_value(fn
      %{"name" => name, "field" => %{"name" => "Status"}} -> name
      _ -> nil
    end)
  end

  defp normalize_project_item(item, assignee_filter) do
    issue = item["content"]

    case issue do
      %{"number" => number} ->
        assignee_login = get_in(issue, ["assignees", "nodes", Access.at(0), "login"])

        %Issue{
          id: to_string(number),
          identifier: "##{number}",
          title: issue["title"],
          description: issue["body"],
          priority: nil,
          state: item_status(item) || (if issue["state"] == "closed", do: "closed", else: "open"),
          branch_name: nil,
          url: issue["url"],
          assignee_id: assignee_login,
          blocked_by: [],
          labels: extract_labels(issue),
          assigned_to_worker: assigned_to_worker?(assignee_login, assignee_filter),
          created_at: parse_datetime(issue["createdAt"]),
          updated_at: parse_datetime(issue["updatedAt"])
        }

      _ ->
        nil
    end
  end

  defp routing_assignee_filter(tracker) do
    case tracker.assignee do
      nil -> {:ok, nil}
      assignee -> build_assignee_filter(assignee)
    end
  end

  defp build_assignee_filter(assignee) do
    case String.trim(assignee) do
      "" -> {:ok, nil}
      "me" -> resolve_viewer_assignee_filter()
      login -> {:ok, %{match_values: MapSet.new([login])}}
    end
  end

  defp resolve_viewer_assignee_filter do
    case rest(:get, "/user") do
      {:ok, %{body: %{"login" => login}}} when is_binary(login) ->
        {:ok, %{match_values: MapSet.new([String.trim(login)])}}

      _ ->
        {:error, :missing_github_viewer_identity}
    end
  end

  defp assigned_to_worker?(_login, nil), do: true

  defp assigned_to_worker?(login, %{match_values: match_values}) when is_binary(login) do
    MapSet.member?(match_values, login)
  end

  defp assigned_to_worker?(_login, _filter), do: false

  defp terminal_state?(normalized, terminal_states) do
    normalized == "closed" or
      Enum.any?(terminal_states, fn s -> String.downcase(s) == normalized end)
  end

  defp check_config(tracker) do
    cond do
      is_nil(tracker.api_key) -> {:error, :missing_github_token}
      is_nil(tracker.project_slug) -> {:error, :missing_github_repo}
      is_nil(tracker.project_number) -> {:error, :missing_github_project_number}
      true -> :ok
    end
  end

  defp graphql(query, variables) do
    with {:ok, headers} <- api_headers() do
      result =
        Req.post(@graphql_url,
          headers: headers,
          json: %{"query" => query, "variables" => variables},
          connect_options: [timeout: 30_000]
        )

      case result do
        {:ok, %{status: 200, body: body}} ->
          case body do
            %{"errors" => [_ | _] = errors} ->
              Logger.error("GitHub GraphQL errors: #{inspect(errors)}")
              {:error, {:github_graphql_errors, errors}}

            _ ->
              {:ok, body}
          end

        {:ok, response} ->
          Logger.error("GitHub GraphQL request failed status=#{response.status}#{error_context(response.body)}")
          {:error, {:github_api_status, response.status}}

        {:error, reason} ->
          Logger.error("GitHub GraphQL request failed: #{inspect(reason)}")
          {:error, {:github_api_request, reason}}
      end
    end
  end

  defp api_headers do
    case Config.settings!().tracker.api_key do
      nil ->
        {:error, :missing_github_token}

      token ->
        {:ok,
         [
           {"Authorization", "Bearer #{token}"},
           {"Accept", "application/vnd.github+json"},
           {"X-GitHub-Api-Version", "2022-11-28"}
         ]}
    end
  end

  defp extract_labels(%{"labels" => %{"nodes" => nodes}}) when is_list(nodes) do
    nodes |> Enum.map(& &1["name"]) |> Enum.reject(&is_nil/1) |> Enum.map(&String.downcase/1)
  end

  defp extract_labels(%{"labels" => nodes}) when is_list(nodes) do
    nodes |> Enum.map(& &1["name"]) |> Enum.reject(&is_nil/1) |> Enum.map(&String.downcase/1)
  end

  defp extract_labels(_), do: []

  defp parse_datetime(nil), do: nil

  defp parse_datetime(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp error_context(body) do
    summary =
      case body do
        b when is_binary(b) ->
          b
          |> String.replace(~r/\s+/, " ")
          |> String.trim()
          |> then(fn s ->
            if byte_size(s) > @max_error_body_log_bytes,
              do: binary_part(s, 0, @max_error_body_log_bytes) <> "...<truncated>",
              else: s
          end)
          |> inspect()

        other ->
          inspect(other, limit: 20, printable_limit: @max_error_body_log_bytes)
      end

    " body=" <> summary
  end
end
