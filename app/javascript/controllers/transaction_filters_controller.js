import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  static targets = ["menu", "group"];
  static values = { accounts: Object };

  disconnect() {
    clearTimeout(this.searchTimeout);
  }

  searchOnBlur({ target, relatedTarget }) {
    clearTimeout(this.searchTimeout);
    const popover = relatedTarget?.closest('[data-controller~="DS--popover"]');
    if (
      target.value === target.defaultValue ||
      (popover && this.element.contains(popover))
    )
      return;

    this.searchTimeout = setTimeout(() => {
      const openTrigger = this.element.querySelector(
        '[data-ds--popover-target="button"][aria-expanded="true"]',
      );
      if (!openTrigger) {
        this.element.requestSubmit();
      }
    }, 500);
  }

  searchOnEnter(event) {
    if (event.isComposing) return;

    event.preventDefault();
    this.element.requestSubmit();
  }

  beforeSubmit({ submitter }) {
    clearTimeout(this.searchTimeout);
    if (!submitter?.hasAttribute("data-apply-transaction-filters")) {
      this.discard();
    }
  }

  // The text search shares this form and can submit while the panel is closed.
  // Only the panel's filters belong to the draft.
  discard() {
    if (!this.hasMenuTarget) return;
    for (const input of this.menuTarget.querySelectorAll("input[name]")) {
      if (input.type === "checkbox") {
        input.checked = input.defaultChecked;
        input.indeterminate = false;
      } else {
        input.value = input.defaultValue;
      }
    }
    for (const select of this.menuTarget.querySelectorAll("select[name]")) {
      select.selectedIndex =
        Array.from(select.options).find((option) => option.defaultSelected)
          ?.index ?? 0;
    }
    for (const group of this.groupTargets) {
      group.dispatchEvent(new Event("reset"));
    }
  }

  prepare({ formData }) {
    this.#alignMonth(formData);
    this.#preserveUneditedAccounts(formData);
  }

  // Browsing to a month is explicit. Only move it when a date edit puts
  // the displayed month entirely outside the submitted range.
  #alignMonth(formData) {
    const month = formData.get("month");
    if (!month) return;

    const start = this.element.elements.namedItem("q[start_date]");
    const end = this.element.elements.namedItem("q[end_date]");
    if (
      start?.value === start?.defaultValue &&
      end?.value === end?.defaultValue
    )
      return;

    const first = start?.value.slice(0, 7);
    const last = end?.value.slice(0, 7);
    if (first && month < first) {
      formData.set("month", first);
    } else if (last && month > last) {
      formData.set("month", last);
    }
  }

  // Older links can contain intersecting account IDs and names, including
  // an empty intersection that no set of checked boxes can represent.
  #preserveUneditedAccounts(formData) {
    if (!this.hasAccountsValue) return;
    const boxes = this.element.querySelectorAll(
      'input[type=checkbox][name="q[account_ids][]"]',
    );
    if (Array.from(boxes).some((box) => box.checked !== box.defaultChecked))
      return;

    formData.delete("q[account_ids][]");
    formData.delete("q[accounts][]");
    for (const [field, values] of Object.entries(this.accountsValue)) {
      const name = `q[${field}][]`;
      for (const value of values) formData.append(name, value);
    }
  }
}
