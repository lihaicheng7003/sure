// Normalize "1,234.56" and "1.234,56" to decimal text without losing digits.
//
// When a `separator` hint is provided (e.g., from currency metadata), parsing is
// deterministic. Without a hint, a heuristic detects the format from the string.
export function normalizeLocaleNumber(value, { separator } = {}) {
  const cleaned = value.replace(/\s/g, "")

  // Deterministic parsing when the currency's decimal separator is known
  if (separator === ",") {
    return cleaned.replace(/\./g, "").replace(",", ".")
  }
  if (separator === ".") {
    return cleaned.replace(/,/g, "")
  }

  // Heuristic: detect separator from the string when no hint is available.
  const lastComma = cleaned.lastIndexOf(",")
  const lastDot = cleaned.lastIndexOf(".")

  if (lastComma > lastDot) {
    // When there's no dot present and exactly 3 digits follow the last comma,
    // treat comma as a thousands separator (e.g., "1,234" → 1234, "12,345" → 12345)
    const digitsAfterComma = cleaned.length - lastComma - 1
    if (lastDot === -1 && digitsAfterComma === 3) {
      return cleaned.replace(/,/g, "")
    }

    // Comma is the decimal separator (e.g., "1.234,56" or "256,54")
    return cleaned.replace(/\./g, "").replace(",", ".")
  }

  // Dot is the decimal separator (e.g., "1,234.56" or "256.54")
  return cleaned.replace(/,/g, "")
}

export default function parseLocaleFloat(value, options) {
  return Number.parseFloat(typeof value === "string" ? normalizeLocaleNumber(value, options) : value) || 0
}
