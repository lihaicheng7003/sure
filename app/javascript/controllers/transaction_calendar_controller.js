import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  refreshAfterSubmit(event) {
    if (event.detail.success && !event.detail.formSubmission.isSafe)
      this.refreshAfterEdit(event);
  }

  refreshAfterEdit({ target }) {
    if (!target.closest("#drawer, #modal")) return;

    const frame = this.element;
    if (frame.src) {
      frame.reload();
    } else {
      frame.src = window.location.href;
    }
  }
}
