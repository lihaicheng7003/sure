import { Controller } from "@hotwired/stimulus";
import { parseAmountPasteText } from "utils/parse_amount_paste";
import {
  amountBoundViolation,
  evaluateAmountInput,
  formatAmountForDisplay,
  fixedAmountText,
  formatUnroundedAmount,
  hasWholeNumberGrouping,
  isAmountExpression,
  normalizeOperators,
  precisionFromStep,
} from "utils/evaluate_amount_expression";

// Whether the operator row was left open, per device. Shared by every money
// field, so someone who wants a plain amount field keeps it closed everywhere.
// The in-memory copy keeps the choice for this page when storage is blocked.
const CALCULATOR_STORAGE_KEY = "moneyField.calculatorOpen";
let calculatorOpen = readStoredCalculatorOpen();

function readStoredCalculatorOpen() {
  try {
    return window.localStorage.getItem(CALCULATOR_STORAGE_KEY) === "true";
  } catch {
    return false;
  }
}

function storeCalculatorOpen(open) {
  calculatorOpen = open;
  try {
    window.localStorage.setItem(CALCULATOR_STORAGE_KEY, String(open));
  } catch {
    // Private browsing or blocked storage: the in-memory copy still applies.
  }
}

// A focusout caused by a pointer press waits this long after the release for
// the click that follows it (on touch, the synthetic mouse events come later).
const POINTER_CLICK_GRACE_MS = 700;

// Ids for the operator rows, given out on the client so a field cloned from a
// <template> (a repeated form row) does not share its row's id with others.
let operatorsIdCount = 0;

// Connects to data-controller="money-field"
// when currency select change, update the input value with the correct placeholder and step
export default class extends Controller {
  static targets = ["amount", "currency", "symbol", "preview", "toggle", "operators"];
  static values = {
    precision: Number,
    step: String,
    min: Number,
    max: String,
    invalidMessage: String,
    precisionMessage: String,
    minMessage: String,
    maxMessage: String,
    separator: String,
    delimiter: String,
    separatorCurrency: String,
    currencySource: String,
    placeholder: String,
    examplePlaceholder: String,
    showLabel: String,
    hideLabel: String,
  };

  // Whether a pointer is pressed, and when it was last released. Focus moves
  // on the press, but the click lands on release, so a field that closes its
  // row on focusout waits for that click before the layout below it shifts.
  pointer = { pressed: false, releasedAt: 0 };

  connect() {
    // The amount field's displayed value can use a comma decimal, but the
    // server only accepts a dot (see #canonicalizeForSubmit below), so every
    // form containing this field needs its data intercepted at submit time.
    this.form = this.element.closest("form");
    this.canonicalizeForSubmit = this.canonicalizeForSubmit.bind(this);
    this.form?.addEventListener("formdata", this.canonicalizeForSubmit);

    // The field is a plain text input (not type="number"), so nothing else
    // stops a second decimal separator from being typed — and an amount
    // evaluateAmountExpression rejects (more than one comma/dot) is left
    // untouched by both #normalizeAmount and #canonicalizeForSubmit below,
    // so it would otherwise reach the server exactly as typed and get
    // silently mismangled by Rails' decimal typecast. Blocking the keystroke
    // that would create a second separator keeps that state unreachable by
    // typing in the first place.
    this.guardSeparator = this.guardSeparator.bind(this);
    this.amountTarget.addEventListener("beforeinput", this.guardSeparator);

    // The field being a text input means the browser applies no numeric
    // constraint at all (unlike the old type="number" field, which refused
    // to even hold a typeMismatch value): without this, an unparseable
    // amount like "100-" or "5/0" is left in the field untouched (by design,
    // see #normalizeAmount below) and would be submitted to the server
    // verbatim, where Rails' lenient decimal typecast (String#to_d) parses
    // only the leading valid portion instead of raising — silently turning
    // "100-" into 100. Tracking validity live on every keystroke (rather
    // than only on blur/submit) means the browser's native constraint
    // validation — which runs before "submit"/"formdata" even fire — is
    // already up to date by the time a submit is attempted, including via
    // Enter in the field, which unlike a submit-button click doesn't blur
    // it first.
    this.updateValidity = this.updateValidity.bind(this);
    this.amountTarget.addEventListener("input", this.updateValidity);
    this.#readInitialPrice();
    this.updateValidity();

    this.updatePreview();
    this.focused = this.element.contains(document.activeElement);
    this.#renderCalculator();
  }

  disconnect() {
    this.form?.removeEventListener("formdata", this.canonicalizeForSubmit);
    this.amountTarget.removeEventListener("beforeinput", this.guardSeparator);
    this.amountTarget.removeEventListener("input", this.updateValidity);
    this.#cancelPendingCollapse();
  }

  #readInitialPrice() {
    const input = this.amountTarget;
    if (!this.hasPrecisionMessageValue || input.value !== input.defaultValue) return;

    // Rails renders ungrouped decimal text. A legacy fractional yen price such
    // as "1.234" must keep that meaning until the user edits it.
    const raw = input.value;
    if (!/^[+-]?\d+[.,]\d+$/.test(raw)) return;
    input.value = raw.replace(/[.,]/, this.separatorValue);
    if (this.#fieldPrecision() === 0 && /[1-9]/.test(raw.split(/[.,]/)[1])) {
      this.unreadText = input.value;
      input.dataset.unreadDecimal = "true";
    }
  }

  #displayAmount(amount, precision, raw) {
    const text = formatAmountForDisplay(amount, precision, raw);
    return this.hasPrecisionMessageValue ? text.replace(/[.,]/, this.separatorValue) : text;
  }

  // A blank field is left to the existing `required` attribute (if any) to
  // flag, not this — only non-empty text that fails to parse as an amount
  // or expression is a typeMismatch-equivalent here. A parseable amount is
  // also checked against the caller's min/max (rangeUnderflow/-Overflow
  // equivalents), which the text input no longer enforces natively — e.g.
  // a trade's price and fee (min: 0) would otherwise accept "-10". Since
  // auto_submit_form submits via requestSubmit(), which runs constraint
  // validation, an out-of-range value is blocked there too.
  updateValidity(event) {
    // An input event is an edit, even one that leaves the same text (select
    // all and paste it again): the text is then the user's for the selected
    // currency.
    if (event?.type === "input") this.unreadText = undefined;

    const raw = this.amountTarget.value.trim();
    if (raw === "") {
      this.amountTarget.setCustomValidity("");
      return;
    }

    const result = this.#isUnreadAfterCurrencySwitch()
      ? null
      : evaluateAmountInput(raw, this.#readOptions());
    if (result === null) {
      this.amountTarget.setCustomValidity(
        this.amountTarget.dataset.unreadDecimal
          ? this.precisionMessageValue
          : this.invalidMessageValue || "Enter a valid amount or expression.",
      );
      return;
    }

    if (this.#exceedsPrecision(raw, result, this.#fieldPrecision())) {
      this.amountTarget.setCustomValidity(this.precisionMessageValue);
      return;
    }

    const violation = amountBoundViolation(result, {
      min: this.hasMinValue ? this.minValue : undefined,
      max: this.hasMaxValue ? Number(this.maxValue) : undefined,
      precision: this.#fieldPrecision(),
    });
    const messages = { min: this.minMessageValue, max: this.maxMessageValue };
    this.amountTarget.setCustomValidity(
      violation ? messages[violation] || violation : "",
    );
  }

  // Apart from the character filter below, only guards plain typed
  // characters (inputType "insertText"): paste has
  // its own handling (#pasteAmount, which replaces the whole value with an
  // already-clean parse), and IME composition/autofill are left alone so
  // this never fights a browser or assistive-tech input method. Scoped to
  // the number *token* under the cursor (bounded by +-*/ on either side),
  // not the whole field, so a second operand's own decimal point in an
  // expression like "12,50+4,30" still works — only a second separator
  // within the same number is blocked, unless it's replacing the existing
  // one (a text selection that spans it), so correcting via select-and-
  // retype still works.
  // A whole-number field (precision 0) has no decimal point, so a repeated
  // separator there is thousands grouping ("150.000.000") and is allowed.
  guardSeparator(event) {
    // Only digits, separators, operators and spaces make an amount or an
    // expression; anything else typed or dropped in is not entered at all.
    // The operator glyphs (×, ÷, −) and the letter x are entered as the
    // operator they mean, never dropped: dropping the × or x from "12×4" or
    // "12x4" would leave the amount 124.
    const typedOrDropped = ["insertText", "insertFromDrop"].includes(event.inputType);
    const raw = event.data ?? event.dataTransfer?.getData("text/plain") ?? "";
    const inserted = normalizeOperators(raw);
    if (typedOrDropped && /[^\d.,+\-*/\s]/.test(inserted)) {
      event.preventDefault();
      return;
    }
    if (typedOrDropped && inserted !== raw) {
      event.preventDefault();
      const input = event.target;
      const start = input.selectionStart ?? input.value.length;
      const end = input.selectionEnd ?? input.value.length;
      input.setRangeText(inserted, start, end, "end");
      input.dispatchEvent(new Event("input", { bubbles: true }));
      return;
    }
    if (event.inputType !== "insertText" || !/[.,]/.test(event.data || "")) return;
    if (this.#fieldPrecision() === 0) return;

    const { selectionStart, selectionEnd, value } = event.target;
    let tokenStart = selectionStart;
    while (tokenStart > 0 && !/[+\-*/]/.test(value[tokenStart - 1])) tokenStart--;
    let tokenEnd = selectionEnd;
    while (tokenEnd < value.length && !/[+\-*/]/.test(value[tokenEnd])) tokenEnd++;

    const existingOffset = value.slice(tokenStart, tokenEnd).search(/[.,]/);
    if (existingOffset === -1) return;
    const existingIndex = tokenStart + existingOffset;
    if (selectionStart <= existingIndex && existingIndex < selectionEnd) return;

    event.preventDefault();
  }

  handleCurrencyChange(e) {
    this.#updateCurrency(e.target.selectedOptions[0]);
  }

  // A field with its currency picker hidden can follow another field's
  // picker in the same form, named by a CSS selector, so its symbol and
  // precision match.
  followCurrencySource(e) {
    if (e.target !== this.#currencySourceElement()) return;

    this.handleCurrencyChange(e);
  }

  #updateCurrency(option) {
    const { step, symbol, separator, delimiter } = option.dataset;
    const previous = this.#readOptions();
    const raw = this.amountTarget.value;
    const wasUnread = this.#isUnreadAfterCurrencySwitch();

    // Install the selected format before the next keystroke, paste or submit.
    const override = this.stepValue;
    this.amountTarget.step = override && (override === "any" || Number.isFinite(Number(override))) ? override : step;
    this.symbolTarget.textContent = symbol;
    this.separatorValue = separator;
    this.delimiterValue = delimiter ?? "";
    this.separatorCurrencyValue = option.value;
    const precision = this.hasPrecisionValue && Number.isInteger(this.precisionValue)
      ? this.precisionValue
      : precisionFromStep(step);

    if (wasUnread) {
      // A known fractional price can be read again in a decimal currency.
      // An ambiguous grouped expression still requires an explicit edit.
      if (this.amountTarget.dataset.unreadDecimal && precision !== 0) this.unreadText = undefined;
    } else if (raw.trim()) {
      const amount = evaluateAmountInput(raw, previous);
      if (amount === null) {
        if (previous.precision === 0 && hasWholeNumberGrouping(raw)) this.unreadText = raw;
      } else if (this.#exceedsPrecision(raw, amount, precision)) {
        if (precision === 0) {
          this.unreadText = raw;
          this.amountTarget.dataset.unreadDecimal = "true";
        }
      } else {
        this.amountTarget.value = this.#displayAmount(amount, precision, raw);
      }
    }

    this.updateValidity();
    this.updatePreview();
    this.#renderCalculator();
  }

  // Number inputs silently reject pasted formatted values ("20,000 ",
  // "1.234,56", "$1,234.56"), leaving the field blank. Intercept the paste,
  // parse the amount, and insert the plain number instead so copy/paste from
  // statements and spreadsheets just works. Text that is not an amount is left
  // to the browser. The selected currency's decimal separator settles pastes
  // that read both ways, so "1,234" in a euro field is 1.234, not 1234.
  pasteAmount(event) {
    const text = (event.clipboardData || window.clipboardData)?.getData("text") ?? "";
    const precision = this.#fieldPrecision();
    const digits = parseAmountPasteText(text, {
      ...this.#readOptions(),
      separator: this.#pasteSeparator(),
    });
    if (digits === null) return;
    const parsed = Number(digits);
    if (this.#exceedsPrecision(digits, parsed, precision)) return;

    event.preventDefault();
    this.amountTarget.value = this.#displayAmount(parsed, precision, digits);

    // auto_submit_form listens for "change" on number inputs while validation
    // and the goal form's suggestion listen for "input", and assigning .value
    // emits neither.
    this.amountTarget.dispatchEvent(new Event("input", { bubbles: true }));
    this.amountTarget.dispatchEvent(new Event("change", { bubbles: true }));
  }

  // The amount field is a plain text input (not type="number"), so it accepts
  // a comma decimal ("12,50"), a locale-formatted amount ("1.234,56"), or a
  // simple arithmetic expression ("12.50+4.30"), same as pasting does. Runs
  // on blur so the raw text is normalized to a plain number before the field
  // loses focus (including via a submit button click, which blurs the
  // previously focused field before the click fires). Leaves the field
  // untouched when the text isn't a valid amount or expression, so a typo
  // isn't silently replaced with 0 and existing required/numeric validation
  // still catches it on submit.
  normalizeAmount() {
    const raw = this.amountTarget.value;
    if (typeof raw !== "string" || raw.trim() === "") return;

    if (this.#isUnreadAfterCurrencySwitch()) return;

    const precision = this.#fieldPrecision();
    const result = evaluateAmountInput(raw, this.#readOptions());
    if (result === null || this.#exceedsPrecision(raw, result, precision)) return;

    this.amountTarget.value = this.#displayAmount(result, precision, raw);

    this.amountTarget.dispatchEvent(new Event("input", { bubbles: true }));
    this.amountTarget.dispatchEvent(new Event("change", { bubbles: true }));
  }

  // iOS/Android's decimal keypad (inputmode="decimal") has no +/-/*/÷ keys,
  // so typing an expression on a phone is only possible with a physical
  // keyboard. These buttons (the operator row the calculator button opens)
  // insert an operator at the cursor position instead.
  // Bound to "mousedown"/"touchstart", not "click": those fire before the
  // input loses focus, so calling preventDefault() here stops the field
  // from blurring (which would otherwise dismiss the on-screen keyboard).
  // Also bound to "keydown.enter"/"keydown.space" for keyboard activation;
  // preventDefault there is harmless (DS::Button is type="button", and the
  // only other default it'd stop is page scroll on Space) and keeps the key
  // from also activating the button as a click.
  // And bound to "click" for assistive technology, which can activate a
  // button with a click alone (detail 0). A click that follows a press has
  // detail > 0 and is skipped, so the operator is inserted once.
  insertOperator(event) {
    if (event.type === "click" && event.detail !== 0) return;
    event.preventDefault();
    // Never change a disabled amount, whatever reached the button.
    if (this.amountTarget.disabled) return;
    const operator = event.params.operator;
    const input = this.amountTarget;

    input.focus();
    const start = input.selectionStart ?? input.value.length;
    const end = input.selectionEnd ?? input.value.length;

    if (typeof input.setRangeText === "function") {
      input.setRangeText(operator, start, end, "end");
    } else {
      input.value = input.value.slice(0, start) + operator + input.value.slice(end);
    }

    input.dispatchEvent(new Event("input", { bubbles: true }));
  }

  // "=" in the operator row: the same evaluation as leaving the field, run in
  // place so the on-screen keyboard stays up. Bound like insertOperator.
  // Bound to the press (like the operators, to keep focus in the field) and
  // to click. A click after a press has detail > 0 and is skipped; a click
  // with detail 0 comes from assistive technology or the keyboard alone.
  evaluateNow(event) {
    if (event.type === "click" && event.detail !== 0) return;
    event.preventDefault();
    if (this.amountTarget.disabled) return;
    this.amountTarget.focus();
    this.normalizeAmount();
  }

  // Shows the result of a typed expression next to the amount ("= 16.80").
  // A single amount, an empty field or text that does not evaluate shows
  // nothing; the invalid case is reported by updateValidity on submit.
  updatePreview() {
    if (!this.hasPreviewTarget) return;
    // Leaving the field by a press evaluates the amount (see normalizeAmount),
    // which would empty the preview and, in a narrow field, remove its line.
    // Keep it until the press's click has landed; the collapse updates it.
    if (!this.element.contains(document.activeElement) && this.#pointerPending()) return;

    this.#renderPreview();
  }

  #renderPreview() {
    if (!this.hasPreviewTarget) return;

    // An expression still being typed ("12+4+", "12+4,") shows the result of
    // its finished part, so the result does not blink out at each operator.
    const raw = this.amountTarget.value.replace(/[\s+\-*/.,]+$/, "");
    let text = "";
    if (isAmountExpression(raw) && !this.#isUnreadAfterCurrencySwitch()) {
      const result = evaluateAmountInput(raw, this.#readOptions());
      if (result !== null) {
        text = `= ${this.#displayAmount(result, this.#fieldPrecision(), raw)}`;
      }
    }
    this.previewTarget.textContent = text;
  }

  // Fades the input's left edge while the start of a long expression is
  // scrolled out of view. Only a visual cue: the text stays scrollable and
  // editable with the cursor, a click or a swipe.
  updateOverflow = () => {
    requestAnimationFrame(() => {
      this.amountTarget.toggleAttribute("data-clipped", this.amountTarget.scrollLeft > 0);
    });
  };

  // A press on the calculator button never takes focus: from the amount that
  // would close the on-screen keyboard on a phone.
  keepFocus(event) {
    event.preventDefault();
  }

  // Toggles what is on screen, not only the stored choice: with the field
  // unfocused the row is closed even when the choice is "open", and the
  // button then opens it. A pointer press moves focus to the amount so the
  // keyboard comes up; a keyboard press (detail 0) leaves focus on the button.
  toggleCalculator(event) {
    storeCalculatorOpen(!(calculatorOpen && this.focused));
    if (event?.detail !== 0 && document.activeElement !== this.amountTarget) {
      this.amountTarget.focus();
    } else if (!this.element.contains(document.activeElement)) {
      // A click alone (assistive technology, detail 0) from outside the
      // field: focus the button, so the row it opens is not inert.
      this.toggleTarget.focus();
    }
    this.focused = this.element.contains(document.activeElement);
    this.#renderCalculator();
  }

  handleFocusIn() {
    this.#cancelPendingCollapse();
    this.focused = true;
    this.#renderCalculator();
    this.#renderPreview();
  }

  // Closing the row moves everything below the field up. When focus leaves
  // because of a press elsewhere, wait for that press's click before closing,
  // so the click is not lost to the shift. Keyboard focus changes close it
  // right away.
  handleFocusOut(event) {
    if (event.relatedTarget && this.element.contains(event.relatedTarget)) return;

    this.#cancelPendingCollapse();
    const collapse = () => {
      this.pendingCollapse = null;
      if (this.element.contains(document.activeElement)) return;
      this.focused = false;
      this.#renderCalculator();
      this.#renderPreview();
      this.updateOverflow();
    };

    if (!this.#pointerPending()) {
      collapse();
      return;
    }

    const afterClick = () => {
      document.removeEventListener("click", afterClick, true);
      clearTimeout(fallback);
      this.pendingCollapse = setTimeout(collapse, 0);
      this.cancelCollapse = () => clearTimeout(this.pendingCollapse);
    };
    // No click after all (released elsewhere, or no click target): close once
    // the press and its click grace time are over. A press that is still held
    // keeps the row open; pointercancel and window blur end it.
    const giveUp = () => {
      if (this.#pointerPending()) {
        fallback = setTimeout(giveUp, 250);
      } else {
        afterClick();
      }
    };
    document.addEventListener("click", afterClick, true);
    let fallback = setTimeout(giveUp, 1000);
    this.cancelCollapse = () => {
      document.removeEventListener("click", afterClick, true);
      clearTimeout(fallback);
      clearTimeout(this.pendingCollapse);
    };
  }

  #pointerPending() {
    return (
      this.pointer.pressed ||
      performance.now() - this.pointer.releasedAt < POINTER_CLICK_GRACE_MS
    );
  }

  pointerPressed() {
    this.pointer.pressed = true;
  }

  pointerReleased() {
    this.pointer.pressed = false;
    this.pointer.releasedAt = performance.now();
  }

  // A press whose release never arrives (the window lost focus meanwhile)
  // must not keep the row waiting.
  resetPointer() {
    this.pointer.pressed = false;
  }

  // A Turbo morph puts the server's markup back (row closed and inert,
  // default placeholder) without reconnecting the controller, so the state
  // shown on screen is applied again.
  refresh() {
    this.#renderCalculator();
    this.updatePreview();
    this.updateOverflow();
  }

  #cancelPendingCollapse() {
    this.cancelCollapse?.();
    this.cancelCollapse = null;
  }

  // The value displayed on screen may use a comma decimal (see
  // formatAmountForDisplay in evaluate_amount_expression.js), but the
  // server only accepts a dot — Rails' decimal typecast doesn't treat a
  // comma as a decimal point, it just strips it, silently turning "54,43"
  // into 5443. The "formdata" event fires whenever this field's form is
  // serialized — on a native submit and on Turbo's fetch-based one alike —
  // so the submitted entry can be rewritten to the canonical dot form right
  // here, without touching what's still on screen.
  canonicalizeForSubmit(event) {
    if (!this.hasAmountTarget || this.amountTarget.disabled) return;

    const raw = this.amountTarget.value;
    if (typeof raw !== "string" || raw.trim() === "") return;

    if (this.#isUnreadAfterCurrencySwitch()) return;

    const precision = this.#fieldPrecision();
    const result = evaluateAmountInput(raw, this.#readOptions());
    if (result === null || this.#exceedsPrecision(raw, result, precision)) return;

    const canonical =
      precision === null ? formatUnroundedAmount(result) : fixedAmountText(result, precision, raw);
    event.formData.set(this.amountTarget.name, canonical);
  }

  // A picker changed programmatically may not have fired its change event.
  #pasteSeparator() {
    const picker = this.hasCurrencyTarget
      ? this.currencyTarget
      : this.#currencySourceElement();
    if (picker && picker.value !== this.separatorCurrencyValue) {
      return undefined;
    }

    return this.separatorValue;
  }

  // How typed text is read: the field's precision and its currency's
  // thousands delimiter, which a decimal factor in a whole-number field
  // cannot use (see evaluateAmountExpression).
  #readOptions() {
    return {
      precision: this.#fieldPrecision(),
      delimiter: this.delimiterValue,
      exactMaximum: this.hasPrecisionMessageValue ? this.maxValue : undefined,
    };
  }

  // For exact prices keep surplus digits in the input until the user fixes
  // them. Expressions still evaluate at the selected currency's precision.
  #exceedsPrecision(raw, amount, precision) {
    if (!this.hasPrecisionMessageValue || precision === null) return false;
    const text = raw.trim();
    const fraction = text.match(/^[+-]?\d*[.,](\d+)$/)?.[1];
    if (fraction === undefined || Number(text.replace(",", ".")) !== amount) return false;
    return /[1-9]/.test(fraction.slice(precision));
  }

  // The text a currency switch could not read, kept on the
  // amount input so a restored copy of the page (Turbo's cache on back
  // navigation, with a new controller) keeps it.
  get unreadText() {
    return this.amountTarget.dataset.unreadText;
  }

  set unreadText(text) {
    delete this.amountTarget.dataset.unreadDecimal;
    if (text === undefined) {
      delete this.amountTarget.dataset.unreadText;
    } else {
      this.amountTarget.dataset.unreadText = text;
    }
  }

  // True while the field still holds the text a currency switch could not
  // read. Any edit clears it.
  #isUnreadAfterCurrencySwitch() {
    if (this.unreadText === undefined) return false;
    if (this.amountTarget.value === this.unreadText) return true;

    this.unreadText = undefined;
    return false;
  }

  #renderCalculator() {
    if (!this.hasOperatorsTarget) return;

    this.operatorsId ??= `money-field-operators-${++operatorsIdCount}`;
    this.operatorsTarget.id = this.operatorsId;
    // A disabled amount (rendered so, or disabled later by its form) keeps
    // the row closed, even when focus is on the currency select next to it.
    const expanded = calculatorOpen && this.focused && !this.amountTarget.disabled;
    this.operatorsTarget.toggleAttribute("data-expanded", expanded);
    this.operatorsTarget.inert = !expanded;
    this.amountTarget.placeholder =
      expanded && this.examplePlaceholderValue
        ? this.examplePlaceholderValue.replace("%{example}", this.#exampleExpression())
        : this.placeholderValue;

    if (!this.hasToggleTarget) return;
    this.toggleTarget.setAttribute("aria-controls", this.operatorsId);
    this.toggleTarget.setAttribute("aria-expanded", String(expanded));
    const label = expanded ? this.hideLabelValue : this.showLabelValue;
    if (label) this.toggleTarget.setAttribute("aria-label", label);
  }

  // An expression this field accepts, in its current currency: whole numbers
  // where the currency has no decimals, otherwise its decimal separator.
  #exampleExpression() {
    if (this.#fieldPrecision() === 0) return "1250+430";

    const separator = this.separatorValue === "," ? "," : ".";
    return `12${separator}50+4${separator}30`;
  }

  #currencySourceElement() {
    if (!this.hasCurrencySourceValue) return null;

    return this.form?.querySelector(this.currencySourceValue) ?? null;
  }

  // The amount input's step already carries the selected currency's precision,
  // rendered server-side and refreshed on change, so it tracks the live
  // currency selection without a second lookup. BTC's step arrives as
  // "1.0e-08", so the decimal count is derived numerically rather than by
  // counting characters. Returns null when the step declares no precision —
  // step="any", which the trade amount, price and fee fields and the cost basis
  // editor use — so the pasted/normalized value is written unrounded instead of
  // being truncated to a default or display precision that would drop a
  // sub-cent price to "0.00". step="any" wins over the precision value for that
  // reason.
  #fieldPrecision() {
    if (this.amountTarget.step === "any") return null;

    if (this.hasPrecisionValue && Number.isInteger(this.precisionValue)) {
      return this.precisionValue;
    }

    return precisionFromStep(this.amountTarget.step);
  }
}
