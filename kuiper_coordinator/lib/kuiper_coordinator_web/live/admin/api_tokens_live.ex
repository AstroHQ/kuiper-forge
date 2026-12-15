defmodule KuiperCoordinatorWeb.Admin.ApiTokensLive do
  @moduledoc """
  Admin API tokens (parity UI9, api_token_routes.rs): create one (shown once, only in this
  LiveView's memory, never in the URL or flash cookie), list by prefix with last use, revoke (deletes it).
  """
  use KuiperCoordinatorWeb, :live_view

  alias KuiperCoordinator.Admin.ApiTokens

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(page_title: "API tokens", new_token: nil) |> load()}
  end

  # the example uses the address this admin reached the coordinator at
  @impl true
  def handle_params(_params, uri, socket) do
    %URI{scheme: scheme, authority: authority} = URI.parse(uri)
    {:noreply, assign(socket, base_url: "#{scheme}://#{authority}")}
  end

  defp load(socket) do
    assign(socket, tokens: ApiTokens.list(), create_form: to_form(%{}, as: :token))
  end

  @impl true
  def handle_event("create", %{"token" => %{"name" => name}}, socket) do
    case ApiTokens.create(name, socket.assigns.current_admin.username) do
      {:ok, token, record} ->
        {:noreply,
         socket
         |> clear_flash()
         |> assign(new_token: %{name: record.name, token: token})
         |> load()}

      {:error, :invalid_name} ->
        {:noreply, put_flash(socket, :error, "Name must be 1-100 characters")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to create token")}
    end
  end

  def handle_event("dismiss", _params, socket), do: {:noreply, assign(socket, new_token: nil)}

  def handle_event("delete", %{"id" => id}, socket) do
    name = Enum.find_value(socket.assigns.tokens, id, &(&1.id == id && &1.name))

    socket =
      case ApiTokens.delete(id) do
        :ok -> put_flash(socket, :info, "Revoked #{name}")
        {:error, :not_found} -> put_flash(socket, :error, "No such token")
      end

    {:noreply, socket |> assign(new_token: nil) |> load()}
  end

  defp when_(nil), do: "never"
  defp when_(dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")

  defp endpoints do
    [
      {"/api/v1/status", "Fleet counts: agents, capacity, runners, pending jobs"},
      {"/api/v1/agents", "Every registered agent with its live status"},
      {"/api/v1/agents/{id}/logs", "The agent's own uploaded log lines, newest first"}
    ]
  end

  @impl true
  def render(assigns) do
    example =
      ~s(curl -H "Authorization: Bearer $KUIPER_TOKEN" \\\n  ) <>
        assigns.base_url <> "/api/v1/status"

    assigns = assign(assigns, endpoints: endpoints(), example: example)

    ~H"""
    <Layouts.admin
      flash={@flash}
      current_admin={@current_admin}
      failures_24h={@failures_24h}
      active={:api_tokens}
    >
      <.page_header crumb="API tokens">API tokens</.page_header>

      <section class="panel p-5">
        <h2>Create token</h2>
        <p class="mt-1 text-secondary">
          Read-only access to the fleet API, for dashboards and alerting.
        </p>
        <.form
          for={@create_form}
          id="create-token"
          phx-submit="create"
          class="mt-3 grid items-start gap-2.5 sm:grid-cols-[1fr_auto] [&_.fieldset]:mb-0 [&_.fieldset]:py-0"
        >
          <.input
            field={@create_form[:name]}
            placeholder="Name, e.g. grafana"
            aria-label="Token name"
            autocomplete="off"
            maxlength="100"
          />
          <.button variant="primary">Create token</.button>
        </.form>

        <div :if={@new_token} id="new-token" role="status" class="well mt-4 border-success/40 p-4">
          <p>
            Token <strong>{@new_token.name}</strong> created. Copy it now, it won't be shown again.
          </p>
          <code class="mt-2 block select-all break-all text-success">{@new_token.token}</code>
          <button class="btn btn-sm mt-3" id="dismiss-token" phx-click="dismiss">Done</button>
        </div>
      </section>

      <section class="panel overflow-hidden">
        <.panel_header>Tokens</.panel_header>
        <.empty :if={@tokens == []} id="api-tokens-empty">No API tokens yet.</.empty>
        <div :if={@tokens != []} class="overflow-x-auto">
          <table class="table" id="api-tokens">
            <thead>
              <tr>
                <th>Name</th>
                <th>Token</th>
                <th>Created by</th>
                <th>Created</th>
                <th>Last used</th>
                <th>Actions</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={t <- @tokens} id={"token-#{t.id}"}>
                <td class="min-w-32 font-medium [overflow-wrap:anywhere]">{t.name}</td>
                <td><code class="badge badge-neutral">{t.token_prefix}…</code></td>
                <td class="text-secondary">{t.created_by}</td>
                <td class="whitespace-nowrap text-secondary">{when_(t.inserted_at)}</td>
                <td class="whitespace-nowrap text-secondary">{when_(t.last_used_at)}</td>
                <td>
                  <button
                    id={"delete-#{t.id}"}
                    class="btn btn-error btn-sm"
                    phx-click="delete"
                    phx-value-id={t.id}
                    data-confirm={"Revoke #{t.name}? Anything using it stops working."}
                  >
                    Revoke
                  </button>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>

      <section class="panel p-5" id="endpoints">
        <h2>Endpoints</h2>
        <dl class="mt-2 divide-y divide-base-300">
          <div
            :for={{path, about} <- @endpoints}
            class="grid gap-x-6 gap-y-1 py-3 sm:grid-cols-[260px_1fr]"
          >
            <dt><code><span class="text-success">GET</span> {path}</code></dt>
            <dd>{about}</dd>
          </div>
        </dl>
        <pre
          class="well mt-2 overflow-x-auto bg-[#101216] px-4 py-3 text-xs leading-relaxed"
          id="api-example"
        ><code>{@example}</code></pre>
      </section>
    </Layouts.admin>
    """
  end
end
