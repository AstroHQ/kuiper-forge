defmodule KuiperCoordinatorWeb.LogLines do
  @moduledoc """
  Agent log lines in a bounded terminal box: every level colored, a fixed-width level column,
  and times in the browser's local zone. The `.LogView` hook follows the bottom, pauses when you
  scroll up, and shows a "Jump to newest" button. Used by an agent's Logs tab and the fleet's.
  """
  use KuiperCoordinatorWeb, :html

  alias KuiperCoordinator.Agents

  attr :lines, :any, required: true, doc: "the stream of `LogLine`s, oldest first"
  attr :follow, :boolean, required: true, doc: "stick to the bottom: the newest page only"
  attr :hidden, :boolean, default: false
  attr :hosts, :any, default: nil, doc: "agent ids to hostnames, to name each line's agent"

  def log_view(assigns) do
    ~H"""
    <div class={["relative", @hidden && "hidden"]}>
      <div
        id="log-view"
        phx-hook=".LogView"
        phx-update="stream"
        data-follow={to_string(@follow)}
        class="log-view max-h-[70vh] overflow-auto rounded-[9px] border border-base-300 bg-[#101216] py-2 font-mono text-[13px] leading-[1.75] text-[#d6dae0]"
      >
        <div
          :for={{id, l} <- @lines}
          id={id}
          class={["log-line flex flex-wrap gap-x-3.5 px-4 sm:flex-nowrap", row_class(l.level)]}
        >
          <time
            class="log-time shrink-0 text-secondary"
            datetime={iso(l.ts)}
            data-us={l.ts}
            title={utc(l.ts, "%Y-%m-%d %H:%M:%S.%f") <> " UTC"}
          >{utc(l.ts, "%Y-%m-%d %H:%M:%S.%3f")}</time>
          <span class={["log-level shrink-0 whitespace-pre", level_class(l.level)]}>{label(l)}</span>
          <.link
            :if={@hosts}
            navigate={~p"/admin/agents/#{l.agent_id}/logs"}
            class="log-agent w-[150px] shrink-0 truncate text-info hover:underline max-sm:w-auto"
            title={Map.get(@hosts, l.agent_id, l.agent_id)}
          >
            {Map.get(@hosts, l.agent_id, l.agent_id)}
          </.link>
          <span
            class="min-w-0 basis-full whitespace-pre-wrap break-words sm:basis-auto"
            phx-no-format
          ><span class="log-target text-secondary">{l.target}</span> <span class="log-message">{l.message}</span></span>
        </div>
      </div>
      <div id="log-jump-wrap" phx-update="ignore">
        <button
          id="log-jump"
          type="button"
          class="btn btn-primary btn-sm absolute right-5 bottom-3 hidden shadow-lg"
        >
          <.icon name="hero-arrow-down" class="size-4" /> Jump to newest
        </button>
      </div>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".LogView">
      // Follow-tail like a terminal: stick to the bottom while new lines stream in, stop when the
      // reader scrolls up (the jump button brings it back), and show agent times in local time.
      const pad = (n, w = 2) => String(n).padStart(w, "0")
      const localTime = (el) => {
        const us = Number(el.dataset.us)
        if (!Number.isFinite(us) || el.dataset.local) return
        const d = new Date(Math.floor(us / 1000))
        // out of Date's range (a broken agent clock): keep the server's raw fallback
        if (Number.isNaN(d.getTime())) return
        el.textContent = `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ` +
          `${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}.${pad(d.getMilliseconds(), 3)}`
        el.title = `${d.toString()}\n${el.title}`
        el.dataset.local = "1"
      }
      export default {
        mounted() {
          this.jump = document.getElementById("log-jump")
          this.followMode = this.el.dataset.follow === "true"
          this.following = this.followMode
          const zone = Intl.DateTimeFormat().resolvedOptions().timeZone
          if (zone) for (const z of document.querySelectorAll(".local-tz")) z.textContent = zone
          this.localize()
          if (this.following) this.toBottom()
          this.onScroll = () => {
            const atBottom = this.el.scrollHeight - this.el.scrollTop - this.el.clientHeight < 8
            if (this.el.dataset.follow === "true") this.following = atBottom
            // Jump means "to the newest line": only on the newest page, never on an Older one
            this.jump.classList.toggle("hidden", atBottom || this.el.dataset.follow !== "true")
          }
          this.el.addEventListener("scroll", this.onScroll, {passive: true})
          this.jump.addEventListener("click", () => { this.following = true; this.toBottom() })
          // stream inserts don't always re-run updated() on the container, so watch the children
          this.observer = new MutationObserver(() => {
            this.localize()
            if (this.following && this.el.dataset.follow === "true") this.toBottom()
            else this.onScroll()
          })
          this.observer.observe(this.el, {childList: true})
        },
        updated() {
          this.localize()
          // paging patches data-follow on this same hook: follow again on Newest, and open an
          // Older page at its top instead of carrying the newest page's follow over
          const follow = this.el.dataset.follow === "true"
          if (follow && !this.followMode) { this.following = true; this.toBottom() }
          if (!follow && this.followMode) { this.following = false; this.el.scrollTop = 0 }
          this.followMode = follow
        },
        destroyed() { this.observer && this.observer.disconnect() },
        localize() { for (const t of this.el.querySelectorAll("time[data-us]")) localTime(t) },
        toBottom() { this.el.scrollTop = this.el.scrollHeight; this.jump.classList.add("hidden") }
      }
    </script>
    """
  end

  @doc "The levels a log filter offers as `{value, label, hint}`. Each shows itself and everything more severe."
  def levels do
    [
      {"trace", "All", "every level"},
      {"debug", "Debug", "debug and up"},
      {"info", "Info", "info and up"},
      {"warn", "Warn", "warnings and errors"},
      {"error", "Error", "errors only"}
    ]
  end

  defp level_class(1), do: "log-error text-error font-bold"
  defp level_class(2), do: "log-warn text-warning font-bold"
  defp level_class(3), do: "log-info text-success"
  defp level_class(4), do: "log-debug text-[#c2c9d2]"
  defp level_class(_), do: "log-trace text-[#c792ea]"

  # errors and warnings stand out as whole rows
  defp row_class(1), do: "bg-error/10"
  defp row_class(2), do: "bg-warning/[0.07]"
  defp row_class(_), do: nil

  defp label(%{level: level}),
    do: level |> Agents.level_name() |> String.upcase() |> String.pad_leading(5)

  defp utc(micros, fmt) do
    case DateTime.from_unix(micros, :microsecond) do
      {:ok, dt} -> Calendar.strftime(dt, fmt)
      _ -> to_string(micros)
    end
  end

  defp iso(micros) do
    case DateTime.from_unix(micros, :microsecond) do
      {:ok, dt} -> DateTime.to_iso8601(dt)
      _ -> nil
    end
  end
end
