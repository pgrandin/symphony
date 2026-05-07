defmodule SymphonyElixir.Codex.DynamicTool do
  @moduledoc """
  Executes client-side tool calls requested by Codex app-server turns.
  """

  alias SymphonyElixir.Config
  alias SymphonyElixir.GitHub.Client, as: GitHubClient
  alias SymphonyElixir.Linear.Client, as: LinearClient
  alias SymphonyElixir.Notion.Client, as: NotionClient

  @linear_graphql_tool "linear_graphql"
  @linear_graphql_description """
  Execute a raw GraphQL query or mutation against Linear using Symphony's configured auth.
  """
  @linear_graphql_input_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["query"],
    "properties" => %{
      "query" => %{
        "type" => "string",
        "description" => "GraphQL query or mutation document to execute against Linear."
      },
      "variables" => %{
        "type" => ["object", "null"],
        "description" => "Optional GraphQL variables object.",
        "additionalProperties" => true
      }
    }
  }

  @github_api_tool "github_api"
  @github_api_description """
  Call the GitHub REST API or GraphQL API using Symphony's configured auth.
  Use this for issues, comments, labels, PRs, and project board status changes.
  For project board status, use method=GRAPHQL and provide a query string.
  """
  @github_api_input_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["method"],
    "properties" => %{
      "method" => %{
        "type" => "string",
        "enum" => ["GET", "POST", "PATCH", "PUT", "DELETE", "GRAPHQL"],
        "description" => "HTTP method, or GRAPHQL for GraphQL queries/mutations."
      },
      "path" => %{
        "type" => "string",
        "description" => "GitHub REST API path, e.g. /repos/owner/repo/issues/42/comments. Required for REST methods."
      },
      "body" => %{
        "type" => ["object", "null"],
        "description" => "JSON request body. For REST: the request body. For GRAPHQL: {\"query\": \"...\", \"variables\": {...}}.",
        "additionalProperties" => true
      }
    }
  }

  @notion_api_tool "notion_api"
  @notion_api_description """
  Call the Notion REST API using Symphony's configured auth. Use this to read or
  write pages, comments, and database entries for the current issue.
  """
  @notion_api_input_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["method", "path"],
    "properties" => %{
      "method" => %{
        "type" => "string",
        "enum" => ["GET", "POST", "PATCH", "DELETE"],
        "description" => "HTTP method."
      },
      "path" => %{
        "type" => "string",
        "description" => "Notion API path, e.g. /pages/{id}, /comments, /databases/{id}/query"
      },
      "body" => %{
        "type" => ["object", "null"],
        "description" => "Optional JSON request body.",
        "additionalProperties" => true
      }
    }
  }

  @spec execute(String.t() | nil, term(), keyword()) :: map()
  def execute(tool, arguments, opts \\ []) do
    case tool do
      @linear_graphql_tool ->
        execute_linear_graphql(arguments, opts)

      @github_api_tool ->
        execute_github_api(arguments, opts)

      @notion_api_tool ->
        execute_notion_api(arguments, opts)

      other ->
        failure_response(%{
          "error" => %{
            "message" => "Unsupported dynamic tool: #{inspect(other)}.",
            "supportedTools" => supported_tool_names()
          }
        })
    end
  end

  @spec tool_specs() :: [map()]
  def tool_specs do
    tracker_kind = tracker_kind()

    base = []

    base =
      if tracker_kind == "linear" do
        base ++
          [
            %{
              "name" => @linear_graphql_tool,
              "description" => @linear_graphql_description,
              "inputSchema" => @linear_graphql_input_schema
            }
          ]
      else
        base
      end

    base =
      if tracker_kind in ["github", "notion"] do
        base ++
          [
            %{
              "name" => @github_api_tool,
              "description" => @github_api_description,
              "inputSchema" => @github_api_input_schema
            }
          ]
      else
        base
      end

    base =
      if tracker_kind == "notion" do
        base ++
          [
            %{
              "name" => @notion_api_tool,
              "description" => @notion_api_description,
              "inputSchema" => @notion_api_input_schema
            }
          ]
      else
        base
      end

    base
  end

  defp tracker_kind do
    try do
      Config.settings!().tracker.kind
    rescue
      _ -> nil
    end
  end

  defp execute_linear_graphql(arguments, opts) do
    linear_client = Keyword.get(opts, :linear_client, &LinearClient.graphql/3)

    with {:ok, query, variables} <- normalize_linear_graphql_arguments(arguments),
         {:ok, response} <- linear_client.(query, variables, []) do
      graphql_response(response)
    else
      {:error, reason} ->
        failure_response(linear_tool_error_payload(reason))
    end
  end

  defp execute_github_api(arguments, opts) do
    github_client = Keyword.get(opts, :github_client, &GitHubClient.rest/3)

    with {:ok, method, path, body} <- normalize_github_api_arguments(arguments) do
      result =
        if method == :graphql do
          github_graphql_client = Keyword.get(opts, :github_graphql_client, &GitHubClient.graphql_raw/2)
          github_graphql_client.(body["query"] || body[:query], body["variables"] || body[:variables] || %{})
        else
          github_client.(method, path, body)
        end

      case result do
        {:ok, response} ->
          body_to_encode = if is_map(response) && Map.has_key?(response, :body), do: response.body, else: response
          dynamic_tool_response(true, encode_payload(body_to_encode))

        {:error, reason} ->
          failure_response(github_tool_error_payload(reason))
      end
    else
      {:error, reason} ->
        failure_response(github_tool_error_payload(reason))
    end
  end

  defp normalize_linear_graphql_arguments(arguments) when is_binary(arguments) do
    case String.trim(arguments) do
      "" -> {:error, :missing_query}
      query -> {:ok, query, %{}}
    end
  end

  defp normalize_linear_graphql_arguments(arguments) when is_map(arguments) do
    case normalize_query(arguments) do
      {:ok, query} ->
        case normalize_variables(arguments) do
          {:ok, variables} -> {:ok, query, variables}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp normalize_linear_graphql_arguments(_arguments), do: {:error, :invalid_arguments}

  defp normalize_github_api_arguments(arguments) when is_map(arguments) do
    method_str = Map.get(arguments, "method") || Map.get(arguments, :method)
    path = Map.get(arguments, "path") || Map.get(arguments, :path)
    body = Map.get(arguments, "body") || Map.get(arguments, :body)

    with {:ok, method} <- parse_http_method(method_str),
         :ok <- validate_path(method, path) do
      {:ok, method, path, body}
    end
  end

  defp normalize_github_api_arguments(_), do: {:error, :invalid_github_arguments}

  defp execute_notion_api(arguments, opts) do
    notion_client = Keyword.get(opts, :notion_client, &NotionClient.rest/3)

    with {:ok, method, path, body} <- normalize_notion_api_arguments(arguments),
         {:ok, response} <- notion_client.(method, path, body) do
      dynamic_tool_response(true, encode_payload(response.body))
    else
      {:error, reason} ->
        failure_response(notion_tool_error_payload(reason))
    end
  end

  defp normalize_notion_api_arguments(arguments) when is_map(arguments) do
    method_str = Map.get(arguments, "method") || Map.get(arguments, :method)
    path = Map.get(arguments, "path") || Map.get(arguments, :path)
    body = Map.get(arguments, "body") || Map.get(arguments, :body)

    with {:ok, method} <- parse_notion_method(method_str),
         :ok <- validate_path(method, path) do
      {:ok, method, path, body}
    end
  end

  defp normalize_notion_api_arguments(_), do: {:error, :invalid_notion_arguments}

  defp parse_notion_method(m) when is_binary(m) do
    case String.upcase(m) do
      "GET" -> {:ok, :get}
      "POST" -> {:ok, :post}
      "PATCH" -> {:ok, :patch}
      "DELETE" -> {:ok, :delete}
      _ -> {:error, {:invalid_http_method, m}}
    end
  end

  defp parse_notion_method(_), do: {:error, :missing_http_method}

  defp parse_http_method(m) when is_binary(m) do
    case String.upcase(m) do
      "GET" -> {:ok, :get}
      "POST" -> {:ok, :post}
      "PATCH" -> {:ok, :patch}
      "PUT" -> {:ok, :put}
      "DELETE" -> {:ok, :delete}
      "GRAPHQL" -> {:ok, :graphql}
      _ -> {:error, {:invalid_http_method, m}}
    end
  end

  defp parse_http_method(_), do: {:error, :missing_http_method}

  defp validate_path(:graphql, _path), do: :ok
  defp validate_path(_method, path) when is_binary(path) and byte_size(path) > 0, do: :ok
  defp validate_path(_method, _), do: {:error, :missing_github_path}

  defp normalize_query(arguments) do
    case Map.get(arguments, "query") || Map.get(arguments, :query) do
      query when is_binary(query) ->
        case String.trim(query) do
          "" -> {:error, :missing_query}
          trimmed -> {:ok, trimmed}
        end

      _ ->
        {:error, :missing_query}
    end
  end

  defp normalize_variables(arguments) do
    case Map.get(arguments, "variables") || Map.get(arguments, :variables) || %{} do
      variables when is_map(variables) -> {:ok, variables}
      _ -> {:error, :invalid_variables}
    end
  end

  defp graphql_response(response) do
    success =
      case response do
        %{"errors" => errors} when is_list(errors) and errors != [] -> false
        %{errors: errors} when is_list(errors) and errors != [] -> false
        _ -> true
      end

    dynamic_tool_response(success, encode_payload(response))
  end

  defp failure_response(payload) do
    dynamic_tool_response(false, encode_payload(payload))
  end

  defp dynamic_tool_response(success, output) when is_boolean(success) and is_binary(output) do
    %{
      "success" => success,
      "output" => output,
      "contentItems" => [
        %{
          "type" => "inputText",
          "text" => output
        }
      ]
    }
  end

  defp encode_payload(payload) when is_map(payload) or is_list(payload) do
    Jason.encode!(payload, pretty: true)
  end

  defp encode_payload(payload), do: inspect(payload)

  defp linear_tool_error_payload(:missing_query) do
    %{"error" => %{"message" => "`linear_graphql` requires a non-empty `query` string."}}
  end

  defp linear_tool_error_payload(:invalid_arguments) do
    %{
      "error" => %{
        "message" =>
          "`linear_graphql` expects either a GraphQL query string or an object with `query` and optional `variables`."
      }
    }
  end

  defp linear_tool_error_payload(:invalid_variables) do
    %{"error" => %{"message" => "`linear_graphql.variables` must be a JSON object when provided."}}
  end

  defp linear_tool_error_payload(:missing_linear_api_token) do
    %{
      "error" => %{
        "message" =>
          "Symphony is missing Linear auth. Set `tracker.api_key` in `WORKFLOW.md` or export `LINEAR_API_KEY`."
      }
    }
  end

  defp linear_tool_error_payload({:linear_api_status, status}) do
    %{"error" => %{"message" => "Linear GraphQL request failed with HTTP #{status}.", "status" => status}}
  end

  defp linear_tool_error_payload({:linear_api_request, reason}) do
    %{
      "error" => %{
        "message" => "Linear GraphQL request failed before receiving a successful response.",
        "reason" => inspect(reason)
      }
    }
  end

  defp linear_tool_error_payload(reason) do
    %{"error" => %{"message" => "Linear GraphQL tool execution failed.", "reason" => inspect(reason)}}
  end

  defp github_tool_error_payload(:missing_http_method) do
    %{"error" => %{"message" => "`github_api` requires a `method` field (GET, POST, PATCH, PUT, DELETE)."}}
  end

  defp github_tool_error_payload({:invalid_http_method, m}) do
    %{"error" => %{"message" => "Invalid HTTP method: #{inspect(m)}. Use GET, POST, PATCH, PUT, or DELETE."}}
  end

  defp github_tool_error_payload(:missing_github_path) do
    %{"error" => %{"message" => "`github_api` requires a non-empty `path` string."}}
  end

  defp github_tool_error_payload(:invalid_github_arguments) do
    %{"error" => %{"message" => "`github_api` expects an object with `method` and `path` fields."}}
  end

  defp github_tool_error_payload(:missing_github_token) do
    %{
      "error" => %{
        "message" =>
          "Symphony is missing GitHub auth. Set `tracker.api_key` in `WORKFLOW.md` or export `GITHUB_TOKEN`."
      }
    }
  end

  defp github_tool_error_payload({:github_api_status, status}) do
    %{"error" => %{"message" => "GitHub API request failed with HTTP #{status}.", "status" => status}}
  end

  defp github_tool_error_payload({:github_api_request, reason}) do
    %{
      "error" => %{
        "message" => "GitHub API request failed before receiving a successful response.",
        "reason" => inspect(reason)
      }
    }
  end

  defp github_tool_error_payload(reason) do
    %{"error" => %{"message" => "GitHub API tool execution failed.", "reason" => inspect(reason)}}
  end

  defp notion_tool_error_payload(:missing_notion_token) do
    %{
      "error" => %{
        "message" => "Symphony is missing Notion auth. Set `tracker.api_key` in `WORKFLOW.md` or export `NOTION_TOKEN`."
      }
    }
  end

  defp notion_tool_error_payload({:notion_api_status, status}) do
    %{"error" => %{"message" => "Notion API request failed with HTTP #{status}.", "status" => status}}
  end

  defp notion_tool_error_payload({:notion_api_request, reason}) do
    %{"error" => %{"message" => "Notion API request failed.", "reason" => inspect(reason)}}
  end

  defp notion_tool_error_payload(reason) do
    %{"error" => %{"message" => "Notion API tool execution failed.", "reason" => inspect(reason)}}
  end

  defp supported_tool_names do
    Enum.map(tool_specs(), & &1["name"])
  end
end
