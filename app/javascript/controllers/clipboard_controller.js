import { Controller } from "@hotwired/stimulus";

// Single source of truth so the icon-swap and label-flash feedback last the
// same time when both copy buttons appear on one page.
const RESET_DELAY_MS = 2000;

export default class extends Controller {
  static targets = ["source", "iconDefault", "iconSuccess", "status"];
  static values = { copiedText: String };

  connect() {
    document.addEventListener("turbo:before-cache", this.reset);
  }

  async copy(event) {
    event.preventDefault();
    const button = event.currentTarget;
    const text = this.hasSourceTarget && this.sourceTarget.textContent;
    if (!text) return;

    this.reset();
    const attempt = new AbortController();
    this.attempt = attempt;
    let copied = false;
    try {
      if (navigator.clipboard?.writeText) {
        await navigator.clipboard.writeText(text);
        copied = true;
      } else {
        // This path must run within the original user gesture on HTTP.
        copied = this.copyFromSelection(text, button);
      }
    } catch {
      // Browsers can deny a clipboard write even when the API is present.
    }

    if (
      attempt.signal.aborted ||
      !button.isConnected ||
      button.getClientRects().length === 0 ||
      !this.hasSourceTarget
    )
      return;

    const currentText = this.sourceTarget.textContent;
    if (copied) {
      if (text === currentText) this.showSuccess(button);
    } else if (currentText) {
      this.showManualCopy(currentText, button);
    }
  }

  copyFromSelection(text, button) {
    const field = document.createElement("textarea");
    field.value = text;
    field.readOnly = true;
    field.tabIndex = -1;
    field.className = "fixed opacity-0 pointer-events-none";
    // A field outside an open modal is inert and cannot receive focus.
    const parent = button.closest("dialog[open]") ?? document.body;
    parent.append(field);
    try {
      field.focus({ preventScroll: true });
      field.select();
      field.setSelectionRange(0, text.length);
      return document.execCommand("copy");
    } finally {
      field.remove();
      button.focus({ preventScroll: true });
    }
  }

  showManualCopy(text, button) {
    if (document.getElementById("clipboard-manual-copy")) return;

    const wrapper = document
      .getElementById("clipboard-manual-copy-template")
      .content.firstElementChild.cloneNode(true);
    const dialog = wrapper.querySelector("dialog");
    const field = dialog.querySelector("textarea");
    field.value = text;
    field.addEventListener("focus", () => field.select(), { once: true });
    dialog.addEventListener(
      "close",
      () => {
        if (wrapper.isConnected) button.focus({ preventScroll: true });
        field.value = "";
        wrapper.remove();
        if (this.manualCopy === wrapper) this.manualCopy = null;
      },
      { once: true },
    );
    this.manualCopy = wrapper;
    document.body.append(wrapper);
  }

  showSuccess(button) {
    // Markup that ships explicit default/success icons (invite codes, MFA,
    // profiles) toggles between them.
    if (this.hasIconDefaultTarget && this.hasIconSuccessTarget) {
      const standard = this.iconDefaultTarget;
      const success = this.iconSuccessTarget;
      standard.classList.add("hidden");
      success.classList.remove("hidden");

      // The region already exists in the UI, including when the button is
      // inside a modal. Separate clearing and announcing on repeated copies.
      const status = this.hasStatusTarget ? this.statusTarget : null;
      const statusFrame =
        status &&
        requestAnimationFrame(() => {
          status.textContent = this.copiedTextValue;
        });

      this.scheduleFeedbackReset(() => {
        standard.classList.remove("hidden");
        success.classList.add("hidden");
        if (status) {
          cancelAnimationFrame(statusFrame);
          status.textContent = "";
        }
      });
      return;
    }

    // A single-icon button (e.g. DS::Button) has no icons to swap, so confirm
    // the copy by briefly flipping the button's own label.
    this.flashLabel(button);
  }

  flashLabel(button) {
    // DS::Button renders its icon as an <svg> and its text in `span.truncate`,
    // so scope to that class rather than the first <span> in case an icon ever
    // ships wrapped in a span.
    const label =
      button?.querySelector("span.truncate") ?? button?.querySelector("span");
    if (!label || !this.hasCopiedTextValue) return;

    const originalLabel = label.textContent;
    label.textContent = this.copiedTextValue;
    this.scheduleFeedbackReset(() => {
      label.textContent = originalLabel;
    });
  }

  scheduleFeedbackReset(restore) {
    this.restoreFeedback = restore;
    this.feedbackTimer = setTimeout(() => {
      this.restoreFeedback();
      this.restoreFeedback = null;
    }, RESET_DELAY_MS);
  }

  reset = () => {
    this.attempt?.abort();
    if (this.manualCopy) {
      this.manualCopy.querySelector("textarea").value = "";
      this.manualCopy.remove();
    }
    this.manualCopy = null;
    clearTimeout(this.feedbackTimer);
    this.restoreFeedback?.();
    this.restoreFeedback = null;
  };

  disconnect() {
    document.removeEventListener("turbo:before-cache", this.reset);
    this.reset();
  }
}
