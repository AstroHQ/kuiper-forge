defmodule KuiperCoordinatorWeb.Admin.ImagesLiveTest do
  @moduledoc """
  The fleet's VM images: one row per image across the connected agents, mixed revisions marked,
  and an update dialog that picks agents, leaves out the ones that can't update, and sends each
  chosen agent its own command.
  """
  use KuiperCoordinatorWeb.AdminLiveCase

  alias Cirunner.Agent.{AgentStatus, ImageInfo, UpdateImagesCommand}

  defp status(images, opts \\ []) do
    %AgentStatus{
      supports_image_updates: Keyword.get(opts, :updates, true),
      supports_image_checks: Keyword.get(opts, :checks, true),
      images: images
    }
  end

  defp tahoe(digest, attrs \\ []) do
    struct(
      %ImageInfo{
        name: "tahoe-xcode26",
        source: "ghcr.io/astro/tahoe:26",
        current_digest: digest,
        checked_at: 1_796_000_000
      },
      attrs
    )
  end

  defp seed do
    agent!("mac1", %{hostname: "mac-studio-01"})
    agent!("mac2", %{hostname: "mac-studio-02"})
    agent!("mac3", %{hostname: "mac-mini-03"})

    connect!("mac1", status([tahoe("sha256:aaaaaaaaaaaaaaaa"), %ImageInfo{name: "local-dev"}]))

    connect!(
      "mac2",
      status([
        tahoe("sha256:bbbbbbbbbbbbbbbb", update_available: true, latest_digest: "sha256:cc")
      ])
    )

    # too old to update its images from here
    connect!("mac3", status([tahoe("sha256:aaaaaaaaaaaaaaaa")], updates: false, checks: false))
  end

  test "no agent connected says where images come from", %{conn: conn} do
    agent!("mac1")
    {:ok, view, _} = live(conn, ~p"/admin/images")
    assert has_element?(view, "#catalog-empty", "No agent is connected")
    assert has_element?(view, ~s|#admin-nav a[aria-current="page"]|, "VM images")
    refute has_element?(view, "#check-all")
  end

  test "a connected agent that reports no images is still connected", %{conn: conn} do
    agent!("lin1", %{agent_type: "libvirt"})
    connect!("lin1", status([]))
    {:ok, view, _} = live(conn, ~p"/admin/images")
    assert has_element?(view, "#catalog-empty", "reported no images")
  end

  test "up to date only when every host's copy was checked" do
    install = fn image -> %{agent_id: "a", hostname: "h", image: image} end
    checked = tahoe("sha256:aa")

    catalog =
      &(&1 |> Enum.map(install) |> KuiperCoordinatorWeb.Admin.ImagesLive.catalog() |> hd())

    assert catalog.([checked, checked]).checked?
    refute catalog.([checked, tahoe("sha256:aa", checked_at: 0)]).checked?
    refute catalog.([checked, tahoe("sha256:aa", check_error: "registry down")]).checked?

    # a local copy has nothing to check
    assert catalog.([checked, %ImageInfo{name: "tahoe-xcode26"}]).checked?
  end

  test "one row per image, with its agents and mixed revisions", %{conn: conn} do
    seed()
    {:ok, view, _} = live(conn, ~p"/admin/images")

    assert has_element?(view, "#image-count", "2")
    assert has_element?(view, "#image-tahoe-xcode26", "ghcr.io/astro/tahoe:26")
    assert has_element?(view, "#image-tahoe-xcode26-mixed", "2 revisions across agents")

    for {id, host} <- [
          {"mac1", "mac-studio-01"},
          {"mac2", "mac-studio-02"},
          {"mac3", "mac-mini-03"}
        ] do
      assert has_element?(
               view,
               ~s|#image-tahoe-xcode26 a[href="/admin/agents/#{id}/images"]|,
               host
             )
    end

    assert has_element?(view, "#update-tahoe-xcode26", "Update 1")

    # a local template has no source, so there's nothing to pull
    assert has_element?(view, "#image-local-dev", "Local template")
    assert has_element?(view, "#image-local-dev", "Host managed")
    refute has_element?(view, "#update-local-dev")
  end

  test "the update dialog picks agents and sends each one its own command", %{conn: conn} do
    seed()
    {:ok, view, _} = live(conn, ~p"/admin/images")

    view |> element("#update-tahoe-xcode26") |> render_click()
    assert_patch(view, ~p"/admin/images?update=tahoe-xcode26")
    assert has_element?(view, "#update-modal[role=dialog][aria-modal=true]")

    # the agent that can't update is listed, off and out of the count
    assert has_element?(view, "#pick-mac1[checked]")
    assert has_element?(view, "#pick-mac2[checked]")
    assert has_element?(view, "#pick-mac3[disabled]:not([checked])")
    assert has_element?(view, "#update-submit", "Update on 2 agents")

    # nothing chosen, nothing to send
    render_change(view, "pick", %{"_target" => ["agents"]})
    assert has_element?(view, "#update-submit[disabled]", "Update on 0 agents")
    render_submit(view, "update", %{})
    refute_received {:command, _, _}

    view |> form("#update-form", %{"agents" => ["mac2"]}) |> render_change()
    assert has_element?(view, "#update-submit:not([disabled])", "Update on 1 agent")

    view |> form("#update-form") |> render_submit()
    assert_patch(view, ~p"/admin/images")
    refute has_element?(view, "#update-modal")
    assert render(view) =~ "Update of tahoe-xcode26 sent to mac-studio-02."

    assert_receive {:command, "mac2",
                    {:update_images, %UpdateImagesCommand{images: ["tahoe-xcode26"]}}}

    refute_received {:command, "mac1", _}
    refute_received {:command, "mac3", _}
  end

  test "an agent id the dialog didn't offer is never sent a command", %{conn: conn} do
    seed()
    {:ok, view, _} = live(conn, ~p"/admin/images?update=tahoe-xcode26")

    render_change(view, "pick", %{"agents" => ["mac3", "nope"]})
    assert has_element?(view, "#update-submit[disabled]")
    render_submit(view, "update", %{})
    refute_received {:command, _, _}
  end

  test "a deep link to an image nobody reports says so, and Escape closes it", %{conn: conn} do
    seed()
    {:ok, view, _} = live(conn, ~p"/admin/images?update=gone")
    assert has_element?(view, "#update-gone")
    refute has_element?(view, "#update-form")

    view |> element("#update-modal") |> render_keydown(%{"key" => "Escape"})
    assert_patch(view, ~p"/admin/images")
  end

  test "Check all asks the agents that can check, and names what they found", %{conn: conn} do
    alias Cirunner.Agent.{CommandResult, ImageUpdate, UpdateImagesResult}
    seed()
    {:ok, view, _} = live(conn, ~p"/admin/images")

    assert view |> element("#check-all") |> render_click() =~ "Image check sent to 2 agents"
    assert_receive {:command, "mac1", {:update_images, %UpdateImagesCommand{check_only: true}}}
    assert_receive {:command, "mac2", {:update_images, %UpdateImagesCommand{check_only: true}}}
    refute_received {:command, "mac3", _}

    # a result is shown with its agent's name, as an update's when it wasn't one of the checks
    send(
      view.pid,
      {:agent_event, "mac2",
       {:result,
        %CommandResult{
          command_id: "not-a-check",
          success: true,
          result:
            {:update_images,
             %UpdateImagesResult{images: [%ImageUpdate{name: "tahoe-xcode26", success: true}]}}
        }}}
    )

    assert render(view) =~ "mac-studio-02: Images updated: tahoe-xcode26"
  end
end
