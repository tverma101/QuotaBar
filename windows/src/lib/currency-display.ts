import type { DisplayCurrency, DisplayCurrencyCode } from "@/i18n/locale-meta"
import { SUPPORTED_DISPLAY_CURRENCIES } from "@/i18n/locale-meta"
import { convertFromUsd } from "@/lib/exchange-rates"
import {
  currencyFractionDigits,
  formatMoney,
  getEffectiveIntlLocale,
} from "@/lib/locale-format"

const CURRENCY_SAMPLE_USD = 12.4

const currencyNameCache = new Map<string, string>()
const currencySampleFormatCache = new Map<string, Intl.NumberFormat>()

function currencyDisplayName(intlLocale: string, code: DisplayCurrencyCode): string {
  const key = `${intlLocale}|${code}`
  const cached = currencyNameCache.get(key)
  if (cached !== undefined) return cached
  let name: string = code
  try {
    name = new Intl.DisplayNames([intlLocale], { type: "currency" }).of(code) ?? code
  } catch {
    // keep code
  }
  currencyNameCache.set(key, name)
  return name
}

function currencySampleFormat(intlLocale: string, code: DisplayCurrencyCode): Intl.NumberFormat {
  const key = `${intlLocale}|${code}`
  let formatter = currencySampleFormatCache.get(key)
  if (!formatter) {
    const fractionDigits = currencyFractionDigits(code)
    formatter = new Intl.NumberFormat(intlLocale, {
      style: "currency",
      currency: code,
      minimumFractionDigits: fractionDigits,
      maximumFractionDigits: fractionDigits,
    })
    currencySampleFormatCache.set(key, formatter)
  }
  return formatter
}

export function formatCurrencyOptionLabel(
  code: DisplayCurrencyCode,
  locale?: string,
): string {
  const intlLocale = locale ?? getEffectiveIntlLocale()
  const name = currencyDisplayName(intlLocale, code)
  const converted = convertFromUsd(CURRENCY_SAMPLE_USD, code)
  const sample = currencySampleFormat(intlLocale, code).format(converted)
  return `${code} · ${name} (${sample})`
}

export function buildDisplayCurrencyOptions(
  t: (key: string) => string,
  locale?: string,
): { value: DisplayCurrency; label: string }[] {
  const intlLocale = locale ?? getEffectiveIntlLocale()
  return [
    { value: "auto", label: t("common.auto") },
    ...SUPPORTED_DISPLAY_CURRENCIES.map((code) => ({
      value: code as DisplayCurrency,
      label: formatCurrencyOptionLabel(code, intlLocale),
    })),
  ]
}

/** Format money using explicit target (for previews independent of user setting). */
export function formatMoneyInCurrency(
  amountUsd: number,
  code: DisplayCurrencyCode,
  locale?: string,
): string {
  return formatMoney(amountUsd, { sourceCurrency: "USD", displayCurrency: code, locale })
}
