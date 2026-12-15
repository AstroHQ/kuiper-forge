defmodule KuiperCoordinatorWeb.Admin.UsersLive do
  @moduledoc """
  Admin users (parity UI8, user_routes.rs): list, create (1-64 of `[A-Za-z0-9._-@]`, with a
  confirm field), set a password (ends that user's sessions, keeps your own), delete (not
  yourself; never the last admin, which `Admin.delete_user/2` checks under a row lock).
  """
  use KuiperCoordinatorWeb, :live_view

  alias KuiperCoordinator.Admin

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(page_title: "Admin users", password_for: nil) |> load()}
  end

  defp load(socket) do
    assign(socket, users: Admin.list_users(), create_form: to_form(%{}, as: :user))
  end

  @impl true
  def handle_event("create", %{"user" => p}, socket) do
    case Admin.create_user(p["username"], p["password"], p["confirm"]) do
      {:ok, user} ->
        {:noreply, socket |> put_flash(:info, "Created #{user.username}") |> load()}

      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, message(reason))
         |> assign(create_form: to_form(Map.take(p, ["username"]), as: :user))}
    end
  end

  def handle_event("set_password", %{"username" => name, "pw" => p}, socket) do
    keep = if name == socket.assigns.current_admin.username, do: socket.assigns.admin_session_id

    case Admin.set_password(name, p["password"], p["confirm"], keep: keep) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, "Password set for #{name}")
         |> assign(password_for: nil)
         |> load()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, message(reason))}
    end
  end

  def handle_event("edit_password", params, socket),
    do: {:noreply, assign(socket, password_for: params["username"])}

  def handle_event("delete", %{"username" => name}, socket) do
    case Admin.delete_user(name, socket.assigns.current_admin.username) do
      :ok -> {:noreply, socket |> put_flash(:info, "Deleted #{name}") |> load()}
      {:error, reason} -> {:noreply, socket |> put_flash(:error, message(reason)) |> load()}
    end
  end

  defp message(reason)
       when reason in [:invalid_username, :empty_password, :password_mismatch, :username_taken],
       do: Admin.error_message(reason)

  defp message(:self), do: "You can't delete yourself"
  defp message(:last_admin), do: "Can't delete the last admin"
  defp message(:not_found), do: "No such user"
  defp message(_), do: "Something went wrong"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_admin={@current_admin}
      failures_24h={@failures_24h}
      active={:users}
    >
      <.page_header crumb="Admin users">Admin users</.page_header>

      <section class="panel overflow-hidden">
        <.panel_header>Users</.panel_header>
        <div class="overflow-x-auto">
          <table class="table" id="users">
            <thead>
              <tr>
                <th>User</th>
                <th>Created</th>
                <th>Actions</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={u <- @users} id={"user-#{u.username}"}>
                <td>
                  <div class="flex items-center gap-2.5">
                    <span
                      class="grid size-[30px] shrink-0 place-items-center rounded-full bg-[#f4c6a9] text-xs font-bold text-[#392218]"
                      aria-hidden="true"
                    >
                      {u.username |> String.first() |> String.upcase()}
                    </span>
                    <span class="font-medium">{u.username}</span>
                    <span :if={u.username == @current_admin.username} class="badge badge-neutral">
                      you
                    </span>
                  </div>
                </td>
                <td class="whitespace-nowrap text-secondary">
                  {Calendar.strftime(u.inserted_at, "%Y-%m-%d %H:%M UTC")}
                </td>
                <td>
                  <div class="flex flex-wrap items-center gap-2">
                    <form
                      :if={@password_for == u.username}
                      id={"password-#{u.username}"}
                      phx-submit="set_password"
                      class="flex flex-wrap items-center gap-2"
                    >
                      <input type="hidden" name="username" value={u.username} />
                      <input
                        type="password"
                        name="pw[password]"
                        placeholder="New password"
                        aria-label={"New password for #{u.username}"}
                        class="input input-sm w-40"
                        autocomplete="new-password"
                      />
                      <input
                        type="password"
                        name="pw[confirm]"
                        placeholder="Confirm"
                        aria-label="Confirm the new password"
                        class="input input-sm w-40"
                        autocomplete="new-password"
                      />
                      <button type="submit" class="btn btn-primary btn-sm">Save</button>
                      <button type="button" class="btn btn-sm" phx-click="edit_password">
                        Cancel
                      </button>
                    </form>
                    <button
                      :if={@password_for != u.username}
                      id={"set-password-#{u.username}"}
                      class="btn btn-sm"
                      phx-click="edit_password"
                      phx-value-username={u.username}
                    >
                      Set password
                    </button>
                    <button
                      :if={u.username != @current_admin.username}
                      id={"delete-#{u.username}"}
                      class="btn btn-error btn-sm"
                      phx-click="delete"
                      phx-value-username={u.username}
                      data-confirm={"Delete #{u.username}?"}
                    >
                      Delete
                    </button>
                  </div>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>

      <section class="panel p-5">
        <h2>Create user</h2>
        <p class="mt-1 text-secondary">Admins can see and change everything in the forge.</p>
        <.form
          for={@create_form}
          id="create-user"
          phx-submit="create"
          class="mt-3 grid items-start gap-2.5 md:grid-cols-[1fr_1fr_1fr_auto] [&_.fieldset]:mb-0 [&_.fieldset]:py-0"
        >
          <.input
            field={@create_form[:username]}
            placeholder="Username"
            aria-label="Username"
            autocomplete="off"
          />
          <.input
            field={@create_form[:password]}
            type="password"
            placeholder="Password"
            aria-label="Password"
            autocomplete="new-password"
          />
          <.input
            field={@create_form[:confirm]}
            type="password"
            placeholder="Confirm password"
            aria-label="Confirm password"
            autocomplete="new-password"
          />
          <.button variant="primary">Create user</.button>
        </.form>
      </section>
    </Layouts.admin>
    """
  end
end
