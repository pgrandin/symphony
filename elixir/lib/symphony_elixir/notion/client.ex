defmodule SymphonyElixir.Notion.Client do
  @moduledoc """
  Notion REST API client. The Notion database is the source of truth for issue
  state — each row is an issue, the Status select property is the workflow column.
  """

  require Logger
  alias SymphonyElixir.{Config, Linear.Issue}

  @base_url "https://api.notion.com/v1"
  @notion_version "2022-06-28"
  @page_size 100
  @max_error_body_log_bytes 1_000

  # ---------------------------------------------------------------------------
  # Tracker callbacks
  # ---------------------------------------------------------------------------

  @spec fetch_candidate_issues() :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_candidate_issues do
    tracker = Config.settings!().tracker

    with :ok <- check_config(tracker) do
      fetch_by_statuses(tracker.project_slug, tracker.active_states)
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
        terminal_lower = Enum.map(tracker.terminal_states, &String.downcase/1)

        all_states =
          Enum.filter(state_names, fn s ->
            String.downcase(s) in normalized and
              String.downcase(s) not in ["closed"]
          end)

        fetch_by_statuses(tracker.project_slug, all_states)
      end
    end
  end

  @spec fetch_issue_states_by_ids([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issue_states_by_ids(issue_ids) when is_list(issue_ids) do
    ids = Enum.uniq(issue_ids)

    if ids == [] do
      {:ok, []}
    else
      with :ok <- check_config(Config.settings!().tracker) do
        issues =
          ids
          |> Enum.map(fn id ->
            case rest(:get, "/pages/#{id}") do
              {:ok, %{body: page}} when is_map(page) -> normalize_page(page)
              _ -> nil
            end
          end)
          |> Enum.reject(&is_nil/1)

        {:ok, issues}
      end
    end
  end

  @spec create_comment(String.t(), String.t()) :: :ok | {:error, term()}
  def create_comment(page_id, body) when is_binary(page_id) and is_binary(body) do
    payload = %{
      "parent" => %{"page_id" => page_id},
      "rich_text" => [%{"type" => "text", "text" => %{"content" => truncate(body, 2000)}}]
    }

    case rest(:post, "/comments", payload) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @spec update_issue_state(String.t(), String.t()) :: :ok | {:error, term()}
  def update_issue_state(page_id, state_name) when is_binary(page_id) and is_binary(state_name) do
    payload = %{
      "properties" => %{
        "Status" => %{"select" => %{"name" => state_name}}
      }
    }

    case rest(:patch, "/pages/#{page_id}", payload) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @spec set_url(String.t(), String.t()) :: :ok | {:error, term()}
  def set_url(page_id, url) when is_binary(page_id) and is_binary(url) do
    payload = %{"properties" => %{"URL" => %{"url" => url}}}

    case rest(:patch, "/pages/#{page_id}", payload) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # ---------------------------------------------------------------------------
  # REST helper (also used by dynamic tool)
  # ---------------------------------------------------------------------------

  @spec rest(atom(), String.t(), map() | nil) :: {:ok, map()} | {:error, term()}
  def rest(method, path, body \\ nil) do
    with {:ok, headers} <- api_headers() do
      url = @base_url <> path
      req_opts = [headers: headers, connect_options: [timeout: 30_000]]
      req_opts = if body != nil, do: Keyword.put(req_opts, :json, body), else: req_opts

      result = apply(Req, method, [url, req_opts])

      case result do
        {:ok, %{status: status} = response} when status in 200..299 ->
          {:ok, %{status: status, body: response.body}}

        {:ok, response} ->
          Logger.error(
            "Notion API request failed method=#{method} path=#{path} status=#{response.status}" <>
              error_context(response.body)
          )

          {:error, {:notion_api_status, response.status}}

        {:error, reason} ->
          Logger.error("Notion API request failed method=#{method} path=#{path}: #{inspect(reason)}")
          {:error, {:notion_api_request, reason}}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Private — query helpers
  # ---------------------------------------------------------------------------

  defp fetch_by_statuses(database_id, statuses) when is_list(statuses) do
    if statuses == [] do
      {:ok, []}
    else
      issues =
        statuses
        |> Enum.flat_map(fn status ->
          filter = %{"property" => "Status", "select" => %{"equals" => status}}

          case do_query_paginated(database_id, filter, nil, []) do
            {:ok, pages} -> pages
            {:error, _} -> []
          end
        end)
        |> Enum.uniq_by(& &1.id)

      {:ok, issues}
    end
  end

  defp do_query_paginated(database_id, filter, cursor, acc) do
    body =
      %{"page_size" => @page_size, "filter" => filter}
      |> maybe_put_cursor(cursor)

    case rest(:post, "/databases/#{database_id}/query", body) do
      {:ok, %{body: %{"results" => pages, "has_more" => has_more, "next_cursor" => next_cursor}}} ->
        issues =
          pages
          |> Enum.map(&normalize_page/1)
          |> Enum.reject(&is_nil/1)

        updated_acc = acc ++ issues

        if has_more do
          do_query_paginated(database_id, filter, next_cursor, updated_acc)
        else
          {:ok, updated_acc}
        end

      {:ok, %{body: %{"results" => pages}}} ->
        issues =
          pages
          |> Enum.map(&normalize_page/1)
          |> Enum.reject(&is_nil/1)

        {:ok, acc ++ issues}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_put_cursor(body, nil), do: body
  defp maybe_put_cursor(body, cursor), do: Map.put(body, "start_cursor", cursor)

  # ---------------------------------------------------------------------------
  # Private — normalization
  # ---------------------------------------------------------------------------

  defp normalize_page(%{"id" => id, "properties" => props} = page) when is_map(props) do
    identifier = rich_text_value(props["Identifier"]) || short_id(id)
    title = title_value(props["Title"]) || ""
    branch = rich_text_value(props["Branch"]) || derive_branch_name(identifier, title)

    %Issue{
      id: id,
      identifier: identifier,
      title: title,
      description: rich_text_value(props["Description"]),
      priority: number_value(props["Priority"]),
      state: select_value(props["Status"]),
      branch_name: branch,
      url: url_value(props["userDefined:URL"]) || url_value(props["URL"]) || notion_page_url(id),
      assignee_id: nil,
      blocked_by: [],
      labels: multi_select_values(props["Labels"]),
      assigned_to_worker: true,
      created_at: parse_datetime(page["created_time"]),
      updated_at: parse_datetime(page["last_edited_time"])
    }
  end

  defp normalize_page(_), do: nil

  defp title_value(%{"title" => [%{"text" => %{"content" => text}} | _]}), do: text
  defp title_value(%{"title" => [%{"plain_text" => text} | _]}), do: text
  defp title_value(_), do: nil

  defp rich_text_value(%{"rich_text" => [%{"text" => %{"content" => text}} | _]}), do: text
  defp rich_text_value(%{"rich_text" => [%{"plain_text" => text} | _]}), do: text
  defp rich_text_value(%{"rich_text" => []}), do: nil
  defp rich_text_value(_), do: nil

  defp select_value(%{"select" => %{"name" => name}}), do: name
  defp select_value(%{"select" => nil}), do: nil
  defp select_value(_), do: nil

  defp number_value(%{"number" => n}) when is_number(n), do: round(n)
  defp number_value(_), do: nil

  defp url_value(%{"url" => url}) when is_binary(url), do: url
  defp url_value(_), do: nil

  defp multi_select_values(%{"multi_select" => items}) when is_list(items) do
    Enum.map(items, fn %{"name" => name} -> String.downcase(name) end)
  end

  defp multi_select_values(_), do: []

  defp derive_branch_name(identifier, title) when is_binary(identifier) and is_binary(title) do
    slug =
      title
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 40)

    id_slug = identifier |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-")
    "symphony/#{id_slug}-#{slug}"
  end

  defp derive_branch_name(_, _), do: nil

  defp notion_page_url(id) do
    "https://www.notion.so/#{String.replace(id, "-", "")}"
  end

  defp short_id(id) when is_binary(id) do
    id |> String.split("-") |> List.last() |> String.slice(0, 8)
  end

  # ---------------------------------------------------------------------------
  # Private — misc
  # ---------------------------------------------------------------------------

  defp check_config(tracker) do
    cond do
      is_nil(tracker.api_key) -> {:error, :missing_notion_token}
      is_nil(tracker.project_slug) -> {:error, :missing_notion_database_id}
      true -> :ok
    end
  end

  defp api_headers do
    case Config.settings!().tracker.api_key do
      nil ->
        {:error, :missing_notion_token}

      token ->
        {:ok,
         [
           {"Authorization", "Bearer #{token}"},
           {"Notion-Version", @notion_version},
           {"Content-Type", "application/json"}
         ]}
    end
  end

  defp parse_datetime(nil), do: nil

  defp parse_datetime(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp truncate(text, max) when byte_size(text) > max,
    do: binary_part(text, 0, max) <> "…"

  defp truncate(text, _max), do: text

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
