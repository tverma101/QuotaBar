import type { AppLocale, DisplayCurrency, DisplayCurrencyCode, SupportedUiLocale } from "@/i18n/locale-meta"
import { resolveDisplayCurrency, resolveIntlLocale } from "@/i18n/locale-meta"
import { convertFromUsd, isExchangeRateAvailable } from "@/lib/exchange-rates"

export type LocaleFormatContext = {
  appLocale: AppLocale
  displayCurrency: DisplayCurrency
}

let formatContext: LocaleFormatContext = {
  appLocale: "auto",
  displayCurrency: "auto",
}

export function setLocaleFormatContext(ctx: LocaleFormatContext): void {
  formatContext = ctx
}

export function getLocaleFormatContext(): LocaleFormatContext {
  return formatContext
}

export function getEffectiveUiLocale(): SupportedUiLocale {
  return resolveIntlLocale(formatContext.appLocale) as SupportedUiLocale
}

export function getEffectiveIntlLocale(): string {
  return resolveIntlLocale(formatContext.appLocale)
}

export function getEffectiveDisplayCurrency(): DisplayCurrencyCode {
  return resolveDisplayCurrency(formatContext.displayCurrency, getEffectiveUiLocale())
}

const ZERO_DECIMAL_CURRENCIES = new Set<DisplayCurrencyCode>(["JPY", "KRW"])

export function currencyFractionDigits(code: DisplayCurrencyCode): number {
  return ZERO_DECIMAL_CURRENCIES.has(code) ? 0 : 2
}

export function formatCountNumber(value: number, locale?: string): string {
  if (!Number.isFinite(value)) return "0"
  const maximumFractionDigits = Number.isInteger(value) ? 0 : 2
  return new Intl.NumberFormat(locale ?? getEffectiveIntlLocale(), {
    maximumFractionDigits,
  }).format(value)
}

export function formatFixedPrecisionNumber(value: number, locale?: string): string {
  if (!Number.isFinite(value)) return "0"
  const fractionDigits = Number.isInteger(value) ? 0 : 2
  return new Intl.NumberFormat(locale ?? getEffectiveIntlLocale(), {
    minimumFractionDigits: fractionDigits,
    maximumFractionDigits: fractionDigits,
  }).format(value)
}

/**
 * Format a monetary amount. Provider quotas are reported in USD; converts using cached FX when available.
 * Without a rate the amount stays in USD: relabelling dollars as another currency shows a wrong price.
 */
export function formatMoney(
  amount: number,
  options?: {
    sourceCurrency?: DisplayCurrencyCode
    locale?: string
    displayCurrency?: DisplayCurrencyCode
  },
): string {
  if (!Number.isFinite(amount)) return "—"
  const locale = options?.locale ?? getEffectiveIntlLocale()
  const source = options?.sourceCurrency ?? "USD"
  const requested = options?.displayCurrency ?? getEffectiveDisplayCurrency()
  const target = source === "USD" && !isExchangeRateAvailable(requested) ? "USD" : requested
  let value = amount
  if (source === "USD" && target !== "USD") {
    value = convertFromUsd(amount, target)
  }
  const fractionDigits = currencyFractionDigits(target)
  return new Intl.NumberFormat(locale, {
    style: "currency",
    currency: target,
    minimumFractionDigits: fractionDigits,
    maximumFractionDigits: fractionDigits,
  }).format(value)
}

/** "$34.5K", "$1.2M" — compact amount in the display currency for chart labels and list values. */
export function formatCompactMoney(usd: number): string {
  if (!Number.isFinite(usd)) return "—"
  const requested = getEffectiveDisplayCurrency()
  const currency = isExchangeRateAvailable(requested) ? requested : "USD"
  const value = currency === "USD" ? usd : convertFromUsd(usd, currency)
  if (Math.abs(value) < 1_000) return formatMoney(usd, { sourceCurrency: "USD" })
  return new Intl.NumberFormat(getEffectiveIntlLocale(), {
    style: "currency",
    currency,
    notation: "compact",
    minimumFractionDigits: 0,
    maximumFractionDigits: 1,
  }).format(value)
}

/** @deprecated use formatMoney — kept for tray code paths during migration */
export function formatUsdTrayAmount(amount: number): string {
  return formatMoney(amount, { sourceCurrency: "USD" })
}
