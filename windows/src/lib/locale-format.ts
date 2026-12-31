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

// NumberFormat construction is expensive and these run on every countdown tick
// for every widget, so reuse one formatter per locale/options combination.
const dateTimeFormatCache = new Map<string, Intl.DateTimeFormat>()

export function getDateTimeFormatter(
  options: Intl.DateTimeFormatOptions,
  locale = getEffectiveIntlLocale(),
  key = "",
): Intl.DateTimeFormat {
  const cacheKey = `${locale}|${key}|${JSON.stringify(options)}`
  let formatter = dateTimeFormatCache.get(cacheKey)
  if (!formatter) {
    if (dateTimeFormatCache.size >= 256) dateTimeFormatCache.clear()
    formatter = new Intl.DateTimeFormat(locale, options)
    dateTimeFormatCache.set(cacheKey, formatter)
  }
  return formatter
}

const numberFormatCache = new Map<string, Intl.NumberFormat>()

function getNumberFormat(
  locale: string,
  key: string,
  options: Intl.NumberFormatOptions,
): Intl.NumberFormat {
  const cacheKey = `${locale}|${key}`
  let formatter = numberFormatCache.get(cacheKey)
  if (!formatter) {
    if (numberFormatCache.size >= 256) numberFormatCache.clear()
    formatter = new Intl.NumberFormat(locale, options)
    numberFormatCache.set(cacheKey, formatter)
  }
  return formatter
}

export function formatCountNumber(value: number, locale?: string): string {
  if (!Number.isFinite(value)) return "0"
  const maximumFractionDigits = Number.isInteger(value) ? 0 : 2
  return getNumberFormat(
    locale ?? getEffectiveIntlLocale(),
    `count:${maximumFractionDigits}`,
    { maximumFractionDigits },
  ).format(value)
}

export function formatFixedPrecisionNumber(value: number, locale?: string): string {
  if (!Number.isFinite(value)) return "0"
  return formatNumberWithDigits(value, Number.isInteger(value) ? 0 : 2, locale)
}

/** Fixed-decimal count in the active (or given) locale, e.g. Token Speed values. */
export function formatNumberWithDigits(value: number, fractionDigits: number, locale?: string): string {
  if (!Number.isFinite(value)) return "0"
  const digits = Math.max(0, Math.min(20, Math.trunc(fractionDigits)))
  return getNumberFormat(
    locale ?? getEffectiveIntlLocale(),
    `digits:${digits}`,
    { minimumFractionDigits: digits, maximumFractionDigits: digits },
  ).format(value)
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
  return getNumberFormat(locale, `money:${target}`, {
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
  return getNumberFormat(getEffectiveIntlLocale(), `compact:${currency}`, {
    style: "currency",
    currency,
    notation: "compact",
    minimumFractionDigits: 0,
    maximumFractionDigits: 1,
  }).format(value)
}

/** formatCompactMoney without cents from 10 up ("$69", "$3.21"), for the tightest rows. */
export function formatShortMoney(usd: number): string {
  if (!Number.isFinite(usd)) return "—"
  const requested = getEffectiveDisplayCurrency()
  const currency = isExchangeRateAvailable(requested) ? requested : "USD"
  const value = currency === "USD" ? usd : convertFromUsd(usd, currency)
  if (Math.abs(value) < 10 || Math.abs(value) >= 999.5) return formatCompactMoney(usd)
  return getNumberFormat(getEffectiveIntlLocale(), `short:${currency}`, {
    style: "currency", currency, minimumFractionDigits: 0, maximumFractionDigits: 0,
  }).format(value)
}

/** @deprecated use formatMoney — kept for tray code paths during migration */
export function formatUsdTrayAmount(amount: number): string {
  return formatMoney(amount, { sourceCurrency: "USD" })
}
