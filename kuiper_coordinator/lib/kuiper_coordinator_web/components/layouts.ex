defmodule KuiperCoordinatorWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use KuiperCoordinatorWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_scope, :map,
    default: nil,
    doc: "the current [scope](https://phoenix.hexdocs.pm/scopes.html)"

  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <header class="navbar px-4 sm:px-6 lg:px-8">
      <div class="flex-1">
        <a href="/" class="flex-1 flex w-fit items-center gap-2">
          <img src={~p"/images/logo.svg"} width="36" />
          <span class="text-sm font-semibold">v{Application.spec(:phoenix, :vsn)}</span>
        </a>
      </div>
      <div class="flex-none">
        <ul class="flex px-1 space-x-4 items-center">
          <li>
            <a href="https://phoenixframework.org/" class="btn btn-ghost">Website</a>
          </li>
          <li>
            <a href="https://github.com/phoenixframework/phoenix" class="btn btn-ghost">GitHub</a>
          </li>
          <li>
            <.theme_toggle />
          </li>
          <li>
            <a href="https://phoenix.hexdocs.pm/overview.html" class="btn btn-primary">
              Get Started <span aria-hidden="true">&rarr;</span>
            </a>
          </li>
        </ul>
      </div>
    </header>

    <main class="px-4 py-20 sm:px-6 lg:px-8">
      <div class="mx-auto max-w-2xl space-y-4">
        {render_slot(@inner_block)}
      </div>
    </main>

    <.flash_group flash={@flash} />
    """
  end

  @doc """
  The admin UI shell: brand, the six fleet sections, the notifications bell and the account menu.
  Everything inside takes the `forge` theme; pages outside the admin keep their own.
  """
  attr :flash, :map, required: true
  attr :current_admin, :map, required: true
  attr :active, :atom, default: nil, doc: "which nav item is current"
  attr :failures_24h, :integer, default: 0, doc: "above 0 puts a dot on the bell"
  slot :inner_block, required: true

  def admin(assigns) do
    ~H"""
    <div class="forge min-h-screen" data-theme="forge">
      <header class="border-b border-[#282b31] bg-base-200">
        <div class="workspace flex flex-wrap items-center gap-x-[clamp(18px,4vw,78px)] max-lg:pt-2.5">
          <.link
            navigate={~p"/admin/dashboard"}
            class="flex shrink-0 items-center gap-2.5 text-xl font-bold tracking-[-.85px] whitespace-nowrap"
            id="admin-brand"
          >
            <img src={~p"/images/kuiper/logo.png"} width="44" height="44" alt="" /> Kuiper Forge
          </.link>
          <nav
            class="order-last flex h-11 w-full gap-[clamp(12px,2.2vw,42px)] max-lg:overflow-x-auto max-lg:[scrollbar-width:none] lg:order-none lg:h-[68px] lg:w-auto"
            id="admin-nav"
            aria-label="Main"
            phx-hook=".ShowCurrent"
          >
            <.link
              :for={{key, label, icon, path} <- admin_nav()}
              navigate={path}
              aria-current={@active == key && "page"}
              class="tabline h-full max-sm:text-[13px]"
            >
              <.icon name={icon} class="size-[18px] max-xl:hidden" />
              {label}
            </.link>
          </nav>
          <script :type={Phoenix.LiveView.ColocatedHook} name=".ShowCurrent">
            // on a phone the nav scrolls sideways, and the current page can start out of view
            const show = el => el.querySelector("[aria-current]")?.scrollIntoView({block: "nearest", inline: "nearest"})
            export default {
              mounted() { show(this.el) },
              updated() { show(this.el) },
            }
          </script>
          <div class="ml-auto flex items-center gap-[18px] max-sm:gap-2.5">
            <.live_component
              module={KuiperCoordinatorWeb.Notifications}
              id="notifications-bell"
              count={@failures_24h}
            />
            <span class="h-[22px] w-px bg-base-300 max-sm:hidden" aria-hidden="true"></span>
            <details
              class="dropdown dropdown-end"
              id="account-menu"
              phx-mounted={JS.ignore_attributes(["open"])}
              phx-click-away={JS.remove_attribute("open")}
            >
              <summary
                class="flex cursor-pointer list-none items-center gap-2 text-secondary hover:text-white [&::-webkit-details-marker]:hidden"
                aria-label="Account menu"
              >
                <span class="grid size-[33px] place-items-center rounded-full bg-[#f4c6a9] text-[13px] font-bold text-[#392218] max-sm:size-[29px]">
                  {@current_admin.username |> String.slice(0, 2) |> String.upcase()}
                </span>
                <.icon name="hero-chevron-down-micro" class="size-4 max-lg:hidden" />
              </summary>
              <ul class="menu dropdown-content z-20 mt-2 w-52 rounded-[10px] border border-[#3d424b] bg-[#22262e] p-[5px] shadow-[0_12px_34px_#0007]">
                <li class="menu-title px-2.5 py-2 text-xs font-normal text-secondary">
                  Signed in as
                  <strong class="block truncate text-sm text-base-content" id="current-admin">
                    {@current_admin.username}
                  </strong>
                </li>
                <li :for={{key, label, icon, path} <- account_nav()}>
                  <.link navigate={path} class={@active == key && "menu-active"}>
                    <.icon name={icon} class="size-4" /> {label}
                  </.link>
                </li>
                <li class="mt-1 border-t border-[#3d424b] pt-1">
                  <.link href={~p"/admin/logout"} method="delete" id="sign-out">
                    <.icon name="hero-arrow-left-end-on-rectangle" class="size-4" /> Sign out
                  </.link>
                </li>
              </ul>
            </details>
          </div>
        </div>
      </header>

      <main class="workspace pt-[31px] pb-[72px] max-md:pt-[22px]">
        <div class="grid min-w-0 grid-cols-1 gap-6">
          {render_slot(@inner_block)}
        </div>
      </main>

      <.flash_group flash={@flash} />
    </div>
    """
  end

  defp admin_nav do
    [
      {:dashboard, "Overview", "hero-squares-2x2", ~p"/admin/dashboard"},
      {:agents, "Agents", "hero-server-stack", ~p"/admin/agents"},
      {:jobs, "Jobs", "hero-play-circle", ~p"/admin/jobs"},
      {:metrics, "Metrics", "hero-chart-bar", ~p"/admin/metrics"},
      {:images, "VM images", "hero-cube", ~p"/admin/images"},
      {:diagnostics, "Diagnostics", "hero-wrench-screwdriver", ~p"/admin/errors"}
    ]
  end

  # the pages the design has no nav item for
  defp account_nav do
    [
      {:forges, "Forges", "hero-code-bracket-square", ~p"/admin/forges"},
      {:users, "Users", "hero-users", ~p"/admin/users"},
      {:api_tokens, "API tokens", "hero-key", ~p"/admin/api-tokens"}
    ]
  end

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("We can't find the internet")}
        phx-disconnected={
          show(".phx-client-error #client-error")
          |> JS.remove_attribute("hidden", to: ".phx-client-error #client-error")
        }
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong!")}
        phx-disconnected={
          show(".phx-server-error #server-error")
          |> JS.remove_attribute("hidden", to: ".phx-server-error #server-error")
        }
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div class="card relative flex flex-row items-center border-2 border-base-300 bg-base-300 rounded-full">
      <div class="absolute w-1/3 h-full rounded-full border-1 border-base-200 bg-base-100 brightness-200 left-0 [[data-theme=light]_&]:left-1/3 [[data-theme=dark]_&]:left-2/3 [[data-theme-source=system]_&]:!left-0 transition-[left]" />

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
      >
        <.icon name="hero-computer-desktop-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
      >
        <.icon name="hero-sun-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
      >
        <.icon name="hero-moon-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>
    </div>
    """
  end
end
