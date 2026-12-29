import {
  parseGroupedWholeNumber,
  ungroupInteger,
} from "utils/evaluate_amount_expression";

// The currency symbols carried by config/currencies.yml, restricted to the
// ones that contain no letters. A letter-bearing marker ("kr", "R$", "USD")
// cannot be told apart from prose such as "fee 500" or "TAX 500" without
// consulting the currency list itself, and a paste event has nothing to await,
// so those pastes fall through to the browser untouched.
// test/architecture/currency_paste_symbols_test.rb keeps this list in sync.
const CURRENCY_SYMBOL = "[$£¥֏؋৳฿៛₡₦₨₩₪₫€₭₮₱₲₴₵₸₹₺₼₽₾₿﷼]";

// Only the spaces that locales actually use to group digits ("1 234,56") are
// allowed inside the number. Any other whitespace is a token boundary, not a
// separator, so a multi-cell spreadsheet paste ("100\t200") is rejected rather
// than concatenated into one amount.
const GROUPED_NUMBER = /^([+-]?)(\d[\d.,\u0020\u00a0\u202f]*)$/;

// A single separator followed by exactly three digits ("1,234", "1.234") is
// the one shape that reads both ways: a thousands group or three decimals. Any
// other shape already says which separator is the decimal one, so a separator
// hint is only applied here; forcing it onto "$1,234.56" pasted into a euro
// field would read 1.23456. With no hint a single dot is a decimal point.
const AMBIGUOUS_SEPARATOR = /^\d+([.,])\d{3}$/;

function pastedDecimal(digits, separator) {
  if (/^\d+$/.test(digits)) return digits;
  const grouped = ungroupInteger(digits);
  if (
    grouped !== null &&
    digits.match(AMBIGUOUS_SEPARATOR)?.[1] !== (separator || ".")
  )
    return grouped;

  const decimal = digits.match(/^(.*)([.,])(\d*)$/);
  if (!decimal) return null;
  const [, integer, point, fraction] = decimal;
  if (integer.includes(point)) return null;
  const whole = /^\d+$/.test(integer) ? integer : ungroupInteger(integer);
  return whole === null ? null : `${whole}.${fraction}`;
}

const stripCurrency = (value) =>
  value
    .replace(new RegExp(`^${CURRENCY_SYMBOL}\\s*`), "")
    .replace(new RegExp(`\\s*${CURRENCY_SYMBOL}$`), "")
    .trim();

// Returns the pasted amount as decimal text so even a grouped price keeps
// every digit when it is submitted.
//
// Accept an optional sign, an optional currency symbol on either side, and a
// number. Leave other clipboard content to the browser.
//
// The sign is read before the currency is stripped, because it can sit on
// either side of the symbol ("-$500", "$-500"), and because a negative that is
// only recognised after stripping would post a debit as a credit. Amounts
// wrapped in parentheses are negative, the convention used by most statement
// exports, and the symbol may sit outside them ("$(1,200.00)").
export function parseAmountPasteText(text, options = {}) {
  const trimmed = typeof text === "string" ? text.trim() : "";
  if (trimmed === "") return null;

  let rest = trimmed;
  let negative = false;

  const outerSign = rest.match(/^([+-])\s*/);
  if (outerSign) {
    negative = outerSign[1] === "-";
    rest = rest.slice(outerSign[0].length);
  }

  rest = stripCurrency(rest);

  const parenthesised = rest.match(/^\((.+)\)$/);
  if (parenthesised) {
    negative = true;
    rest = stripCurrency(parenthesised[1].trim());
  }

  const match = rest.match(GROUPED_NUMBER);
  if (!match) return null;
  if (match[1] === "-") negative = true;

  // A whole-number field (precision 0) reads a dot or comma as grouping, the
  // same rule as typing there: "150.000.000" is 150000000, and any other shape
  // is left to the browser instead of being rounded. In a decimal field where
  // "." is not the decimal separator, two or more dots with no comma can only
  // be grouping, so "1.234.567" is read the same way rather than cut at the
  // second dot by the float fallback; for a dot-decimal field, multiple dots
  // are invalid and left to the browser to match typed input.
  const { separator, precision } = options;
  if (precision === 0 && /[.,]/.test(match[2])) {
    const whole = parseGroupedWholeNumber(
      match[2],
      options.exactMaximum,
      options.exactMaximum ? options.delimiter : undefined,
    );
    if (whole === null) return null;
    return negative ? `-${whole}` : String(whole);
  }

  if (
    separator === "." &&
    !match[2].includes(",") &&
    match[2].indexOf(".") !== match[2].lastIndexOf(".")
  ) {
    return null;
  }

  const digits = pastedDecimal(match[2], separator);
  if (digits === null || !Number.isFinite(Number(digits))) return null;

  return negative ? `-${digits}` : digits;
}

export default function parseAmountPaste(text, options) {
  const digits = parseAmountPasteText(text, options);
  return digits === null ? null : Number(digits);
}
