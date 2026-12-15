defmodule KuiperCoordinatorWeb.Admin.ForgesLiveTest do
  @moduledoc """
  The Forges pages (D39-D41): list the stored forges with the fleet's state, add a Forgejo
  forge, edit one without its secrets ever coming back to the browser, remove one; and the
  manifest flow's default sink stores the new GitHub App.
  """
  use KuiperCoordinatorWeb.ConnCase, async: false
  @moduletag :capture_log
  import Phoenix.LiveViewTest

  alias KuiperCoordinator.{Admin, Forges}
  alias KuiperCoordinator.Forges.GitHubAppSink

  @pem "-----BEGIN RSA PRIVATE KEY-----\nMIIsecretkeymaterial\n-----END RSA PRIVATE KEY-----\n"

  setup %{conn: conn} do
    old_admin = Application.get_env(:kuiper_coordinator, :admin)
    Application.put_env(:kuiper_coordinator, :admin, session_timeout_secs: 3600)
    on_exit(fn -> Application.put_env(:kuiper_coordinator, :admin, old_admin || []) end)

    Admin.LoginThrottle.reset()
    {:ok, _} = Admin.create_user("alice", "correct horse", "correct horse")
    conn = post(conn, ~p"/admin/login", %{"username" => "alice", "password" => "correct horse"})
    %{conn: recycle(conn)}
  end

  defp github!(attrs \\ %{}) do
    {:ok, f} =
      Forges.create_forge(
        Map.merge(
          %{
            name: "astro",
            type: :github,
            app_id: 4242,
            private_key: @pem,
            webhook_secret: "whs1"
          },
          attrs
        )
      )

    f
  end

  test "needs a signed-in admin", %{conn: _} do
    conn = build_conn()
    assert {:error, {:redirect, %{to: "/admin/login"}}} = live(conn, ~p"/admin/forges")
  end

  test "lists forges without secrets, each with its mode", %{conn: conn} do
    gh = github!(%{mode: :fixed_capacity, runner_scope: "astro/ci"})

    {:ok, fj} =
      Forges.create_forge(%{
        name: "knope",
        type: :forgejo,
        url: "https://git.example.dev",
        token: "fjtoken-secret",
        scopes: ["lodge"]
      })

    {:ok, view, html} = live(conn, ~p"/admin/forges")
    assert html =~ "astro"
    assert html =~ "4242"
    assert html =~ "knope"
    assert html =~ "https://git.example.dev"
    assert html =~ "lodge"
    refute html =~ "MIIsecretkeymaterial"
    refute html =~ "fjtoken-secret"
    refute html =~ "whs1"
    assert has_element?(view, "#forges-nav-link.btn-active") or html =~ "Forges"
    assert has_element?(view, "#forge-mode-#{gh.id}", "fixed capacity · astro/ci")
    assert has_element?(view, "#forge-mode-#{fj.id}", "polling · 120 s")
    refute has_element?(view, "#fleet-config-error")
  end

  test "a forge's mode is set on its own form, with what the mode needs", %{conn: conn} do
    f = github!()
    {:ok, view, _} = live(conn, ~p"/admin/forges/#{f.id}/edit")

    html = view |> form("#forge-form", forge: %{mode: "fixed_capacity"}) |> render_submit()
    assert html =~ "is needed for fixed capacity"
    assert Forges.get_forge!(f.id).mode == :polling

    view
    |> form("#forge-form", forge: %{mode: "fixed_capacity", runner_scope: "astro"})
    |> render_submit()

    assert_redirect(view, ~p"/admin/forges")
    assert %{mode: :fixed_capacity, runner_scope: "astro"} = Forges.get_forge!(f.id)

    {:ok, view, _} = live(conn, ~p"/admin/forges/#{f.id}/edit")

    view
    |> form("#forge-form", forge: %{mode: "webhook", poll_interval_s: "45"})
    |> render_submit()

    # the stored webhook secret counts
    assert %{mode: :webhook, poll_interval_s: 45} = Forges.get_forge!(f.id)
  end

  test "a Forgejo forge has no fixed capacity to pick", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/admin/forges/forgejo/new")
    assert has_element?(view, ~s|#forge-form option[value="polling"]|)
    assert has_element?(view, ~s|#forge-form option[value="webhook"]|)
    refute has_element?(view, ~s|#forge-form option[value="fixed_capacity"]|)
    refute has_element?(view, ~s|[name="forge[runner_scope]"]|)
  end

  test "the nav has Forges", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/admin/dashboard")
    assert has_element?(view, ~s|#account-menu a[href="/admin/forges"]|, "Forges")
  end

  test "empty state links to both add flows", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/admin/forges")
    assert html =~ "No forges yet"
    assert has_element?(view, ~s|a[href="/admin/forges/github/new"]|)
    assert has_element?(view, ~s|a[href="/admin/forges/forgejo/new"]|)
  end

  test "adds a Forgejo forge, with field errors shown", %{conn: conn} do
    Forges.subscribe()
    {:ok, view, _} = live(conn, ~p"/admin/forges/forgejo/new")

    html =
      view
      |> form("#forge-form",
        forge: %{name: "bad name", url: "ftp://x", token: "", scopes: ""}
      )
      |> render_submit()

    assert html =~ "can&#39;t contain"
    assert html =~ "must be an http(s) URL"
    assert Forges.list_forges() == []

    view
    |> form("#forge-form",
      forge: %{
        name: "knope",
        url: "https://git.example.dev/",
        token: " fj ",
        scopes: "lodge\njfro/repo, @jfro",
        webhook_secret: "hooksecret"
      }
    )
    |> render_submit()

    assert_redirect(view, ~p"/admin/forges")
    assert [f] = Forges.list_forges()
    assert f.type == :forgejo
    assert f.url == "https://git.example.dev"
    assert f.token == "fj"
    assert f.scopes == ["lodge", "jfro/repo", "@jfro"]
    assert f.webhook_secret == "hooksecret"
    assert_receive {:forges_changed}
  end

  test "a failed live check shows the forge's message", %{conn: conn} do
    old = Application.get_env(:kuiper_coordinator, :validate_forges_on_save)
    Application.put_env(:kuiper_coordinator, :validate_forges_on_save, true)

    Application.put_env(:kuiper_coordinator, :forge_req_options,
      plug: fn conn -> Plug.Conn.send_resp(conn, 401, ~s({"message":"token is invalid"})) end
    )

    on_exit(fn ->
      Application.put_env(:kuiper_coordinator, :validate_forges_on_save, old)
      Application.delete_env(:kuiper_coordinator, :forge_req_options)
    end)

    {:ok, view, _} = live(conn, ~p"/admin/forges/forgejo/new")

    html =
      view
      |> form("#forge-form",
        forge: %{name: "knope", url: "https://git.example.dev", token: "t", scopes: "lodge"}
      )
      |> render_submit()

    assert html =~ ~s(id="forge-base-error")
    assert html =~ "token is invalid"
    assert Forges.list_forges() == []
  end

  test "editing never fills secrets back in, and blank keeps them", %{conn: conn} do
    f = github!()
    {:ok, view, html} = live(conn, ~p"/admin/forges/#{f.id}/edit")
    refute html =~ "MIIsecretkeymaterial"
    refute html =~ "whs1"
    assert html =~ "leave blank to keep"
    # the type can't be changed, so there's no type field
    refute has_element?(view, ~s|[name="forge[type]"]|)

    view
    |> form("#forge-form", forge: %{name: "astro-gh", app_id: "4343", private_key: ""})
    |> render_submit()

    assert_redirect(view, ~p"/admin/forges")
    f = Forges.get_forge!(f.id)
    assert f.name == "astro-gh"
    assert f.app_id == 4343
    assert f.private_key == @pem
    assert f.webhook_secret == "whs1"
  end

  test "Check runs the live check even when saves skip it, and shows its message", %{conn: conn} do
    f = github!()
    Forges.subscribe()

    Application.put_env(:kuiper_coordinator, :forge_req_options,
      plug: fn conn -> Plug.Conn.send_resp(conn, 401, ~s({"message":"Bad credentials"})) end
    )

    on_exit(fn -> Application.delete_env(:kuiper_coordinator, :forge_req_options) end)

    {:ok, view, _} = live(conn, ~p"/admin/forges")
    view |> element("#check-forge-#{f.id}") |> render_click()
    assert has_element?(view, "#flash-error", "astro:")
    # the fake test key fails the check before any request
    assert has_element?(view, "#flash-error", "invalid_private_key")
    refute_received {:forges_changed}
    render_click(view, "check", %{"id" => "nope"})
    assert has_element?(view, "#flash-error", "No such forge")
  end

  test "GitHub's post-install redirect says what to do next", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/admin/forges?installation_id=7&setup_action=install")
    assert has_element?(view, "#flash-info", "GitHub App installed. Press Check")
  end

  test "removes a forge", %{conn: conn} do
    f = github!()
    {:ok, view, _} = live(conn, ~p"/admin/forges")
    view |> element("#delete-forge-#{f.id}") |> render_click()
    assert Forges.list_forges() == []
    refute has_element?(view, "#forge-#{f.id}")
  end

  test "an unknown forge id goes back to the list", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/admin/forges"}}} =
             live(conn, ~p"/admin/forges/999999/edit")
  end

  describe "the manifest flow's default sink" do
    @app %{
      app_id: 4242,
      slug: "kuiper-forge",
      name: "Kuiper Forge",
      owner: "AstroHQ",
      html_url: "https://github.com/apps/kuiper-forge",
      private_key: @pem,
      webhook_secret: "whs",
      client_id: nil,
      client_secret: nil
    }

    test "stores the App as a GitHub forge without a live check (it has no install yet)" do
      Application.put_env(:kuiper_coordinator, :validate_forges_on_save, true)
      on_exit(fn -> Application.put_env(:kuiper_coordinator, :validate_forges_on_save, false) end)

      assert GitHubAppSink.impl() == GitHubAppSink
      assert {:ok, f} = GitHubAppSink.save_github_app(@app, "alice")
      assert %{name: "kuiper-forge", type: :github, app_id: 4242, mode: :polling} = f
      assert Forges.get_forge!(f.id).private_key == @pem
      assert Forges.get_forge!(f.id).webhook_secret == "whs"
    end

    test "the App's mode is the forge's" do
      assert {:ok, %{mode: :webhook}} =
               GitHubAppSink.save_github_app(Map.put(@app, :mode, :webhook), "alice")
    end

    test "a taken name gets the App id appended" do
      github!(%{name: "kuiper-forge", app_id: 1})
      assert {:ok, %{name: "kuiper-forge-4242"}} = GitHubAppSink.save_github_app(@app, "alice")
    end
  end
end
