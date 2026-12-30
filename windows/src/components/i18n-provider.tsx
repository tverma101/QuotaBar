import { useEffect } from "react"
import { I18nextProvider } from "react-i18next"
import i18n, { ensureLocaleLoaded } from "@/i18n"
import { resolveUiLocale } from "@/i18n/locale-meta"
import { prefetchExchangeRates } from "@/lib/exchange-rates"
import { setLocaleFormatContext } from "@/lib/locale-format"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"

const EXCHANGE_RATE_RETRY_MS = 5 * 60_000

function LocaleFormatSync() {
  const appLocale = useAppPreferencesStore((s) => s.appLocale)
  const displayCurrency = useAppPreferencesStore((s) => s.displayCurrency)
  const bumpExchangeRatesRevision = useAppPreferencesStore((s) => s.bumpExchangeRatesRevision)

  setLocaleFormatContext({ appLocale, displayCurrency })

  useEffect(() => {
    const lng = resolveUiLocale(appLocale)
    document.documentElement.lang = lng
    void ensureLocaleLoaded(lng).then(() => i18n.changeLanguage(lng))
  }, [appLocale])

  useEffect(() => {
    let cancelled = false
    let retry: ReturnType<typeof setTimeout> | undefined
    const load = () => {
      clearTimeout(retry)
      void prefetchExchangeRates().then((ok) => {
        if (cancelled) return
        if (ok) bumpExchangeRatesRevision()
        else retry = setTimeout(load, EXCHANGE_RATE_RETRY_MS)
      })
    }
    load()
    return () => {
      cancelled = true
      clearTimeout(retry)
    }
  }, [appLocale, displayCurrency, bumpExchangeRatesRevision])

  return null
}

export function I18nProvider({ children }: { children: React.ReactNode }) {
  return (
    <I18nextProvider i18n={i18n}>
      <LocaleFormatSync />
      {children}
    </I18nextProvider>
  )
}
