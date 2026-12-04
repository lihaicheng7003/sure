import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  keepFocus({ target, detail: { originalEvent, url } }) {
    if (originalEvent.detail !== 0) return;

    const linkId = target.id;
    const headingId = `${this.element.id}-heading`;
    // Turbo replaces the entire page. At the current month or a navigation
    // limit the activated link can disappear, so focus the new month title.
    document.addEventListener(
      "turbo:load",
      (event) => {
        if (event.detail.url !== url) return;
        const destination =
          document.getElementById(linkId) ?? document.getElementById(headingId);
        destination?.focus();
      },
      { once: true },
    );
  }
}
