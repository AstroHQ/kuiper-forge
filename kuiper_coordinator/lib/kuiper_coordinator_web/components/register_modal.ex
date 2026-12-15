defmodule KuiperCoordinatorWeb.RegisterModal do
  @moduledoc """
  The fleet page's Register agent dialog (D51, D60): the new token's `kfr1_` bundle, shown once,
  the command that registers each kind of agent with it, and the tokens still pending.
  """
  use KuiperCoordinatorWeb, :html

  alias KuiperCoordinator.Agents

  attr :bundle, :string, default: nil
  attr :error, :string, default: nil
  attr :kind, :string, required: true
  attr :kinds, :list, required: true
  attr :tokens, :list, required: true

  # focus_wrap keeps Tab inside the dialog; focus moves in on open and back to the
  # Register agent button on close.
  def register_modal(assigns) do
    assigns =
      assign(assigns, :close, JS.push("close_register") |> JS.focus(to: "#register-agent"))

    ~H"""
    <div
      id="register-modal"
      class="modal modal-open"
      role="dialog"
      aria-modal="true"
      aria-labelledby="register-title"
      phx-window-keydown={@close}
      phx-key="Escape"
    >
      <.focus_wrap
        id="register-box"
        class="modal-box w-11/12 max-w-[620px] border border-base-300 p-6"
        phx-mounted={JS.focus_first(to: "#register-box")}
      >
        <div class="flex items-start justify-between gap-4">
          <div>
            <h2 id="register-title">Register an agent</h2>
            <p class="mt-1 text-secondary">
              Each token registers one agent and expires after an hour.
            </p>
          </div>
          <button
            type="button"
            class="btn btn-sm btn-square"
            id="register-x"
            aria-label="Close"
            phx-click={@close}
          >
            <.icon name="hero-x-mark" class="size-4" />
          </button>
        </div>

        <div :if={@error} id="register-error" class="alert alert-error mt-4" role="alert">
          <.icon name="hero-exclamation-circle" class="size-5 shrink-0" />
          <span>{@error}</span>
        </div>

        <div
          :if={@bundle}
          class="mt-4 space-y-3 rounded-box border border-warning/40 bg-warning/5 p-4"
        >
          <p class="font-semibold text-warning">
            Registration bundle created. Copy it now, it won't be shown again.
          </p>
          <div class="flex items-start gap-2">
            <pre
              id="register-token"
              tabindex="0"
              class="well max-h-24 min-w-0 flex-1 overflow-y-auto whitespace-pre-wrap break-all px-3 py-2.5 text-xs select-all"
            >{@bundle}</pre>
            <button
              id="register-copy"
              type="button"
              class="btn"
              phx-hook=".CopyText"
              data-copy-target="#register-token"
            >
              <span id="register-copy-label" phx-update="ignore">Copy</span>
            </button>
          </div>
          <div class="flex flex-wrap items-center gap-2.5">
            <span id="register-kind-label">Run it on the agent with</span>
            <div class="segmented" role="radiogroup" aria-labelledby="register-kind-label">
              <button
                :for={k <- @kinds}
                type="button"
                role="radio"
                id={"register-kind-#{k}"}
                aria-checked={to_string(k == @kind)}
                phx-click="register_kind"
                phx-value-kind={k}
              >
                {k}
              </button>
            </div>
          </div>
          <div class="flex items-start gap-2">
            <pre
              id="register-command"
              tabindex="0"
              class="well max-h-24 min-w-0 flex-1 overflow-y-auto whitespace-pre-wrap break-all px-3 py-2.5 text-xs select-all"
            >kuiper-{@kind}-agent register '{@bundle}'</pre>
            <button
              id="register-copy-command"
              type="button"
              class="btn"
              phx-hook=".CopyText"
              data-copy-target="#register-command"
            >
              <span id="register-copy-command-label" phx-update="ignore">Copy</span>
            </button>
          </div>
        </div>

        <div class="well mt-4 overflow-x-auto" id="registration">
          <p :if={@tokens == []} class="px-4 py-3 text-secondary" id="tokens-empty">
            No pending tokens.
          </p>
          <table :if={@tokens != []} class="table" id="tokens">
            <thead>
              <tr>
                <th>Pending token</th>
                <th>Created by</th>
                <th>Expires</th>
                <th><span class="sr-only">Actions</span></th>
              </tr>
            </thead>
            <tbody>
              <tr :for={t <- @tokens} id={"token-#{Agents.token_handle(t.token)}"}>
                <td><code>{Agents.token_prefix(t.token)}</code></td>
                <td class="text-secondary">{t.created_by}</td>
                <td>{Calendar.strftime(t.expires_at, "%Y-%m-%d %H:%M UTC")}</td>
                <td class="text-right">
                  <button
                    class="btn btn-error btn-sm"
                    phx-click="delete_token"
                    phx-value-handle={Agents.token_handle(t.token)}
                    data-confirm="Delete this token? An agent can't register with it afterwards."
                  >
                    Delete
                  </button>
                </td>
              </tr>
            </tbody>
          </table>
        </div>

        <div class="mt-4 flex flex-wrap justify-end gap-2">
          <button id="register-another" type="button" class="btn" phx-click="register_agent">
            {if @bundle, do: "Create another", else: "Create token"}
          </button>
          <button id="register-close" type="button" class="btn btn-primary" phx-click={@close}>
            Done
          </button>
        </div>
      </.focus_wrap>
      <div class="modal-backdrop" phx-click={@close}></div>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".CopyText">
      // The label sits in a phx-update="ignore" span, so a refresh patch mid-"Copied" leaves it
      // be. Plain-HTTP admin URLs (http://host:9480) aren't a secure context and have no
      // navigator.clipboard, so fall back to selecting the text and execCommand("copy").
      export default {
        mounted() {
          const label = this.el.querySelector("[phx-update=ignore]")
          const show = (text) => {
            label.textContent = text
            clearTimeout(this.reset)
            this.reset = setTimeout(() => { label.textContent = "Copy" }, 1500)
          }
          const selectCopy = (target) => {
            const range = document.createRange()
            range.selectNodeContents(target)
            const sel = window.getSelection()
            sel.removeAllRanges()
            sel.addRange(range)
            let ok = false
            try { ok = document.execCommand("copy") } catch (_e) { ok = false }
            // on failure the text stays selected for a manual copy
            if (ok) sel.removeAllRanges()
            show(ok ? "Copied" : "Press Ctrl+C")
          }
          this.el.addEventListener("click", () => {
            const target = document.querySelector(this.el.dataset.copyTarget)
            if (!target) return
            if (window.isSecureContext && navigator.clipboard) {
              navigator.clipboard.writeText(target.innerText.trim())
                .then(() => show("Copied"), () => selectCopy(target))
            } else {
              selectCopy(target)
            }
          })
        },
        destroyed() { clearTimeout(this.reset) }
      }
    </script>
    """
  end
end
