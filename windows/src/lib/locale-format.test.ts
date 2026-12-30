import { afterEach, describe, expect, it, vi } from "vitest"
import { setExchangeRatesForTests } from "@/lib/exchange-rates"
import {
  formatCompactMoney,
  formatCountNumber,
  formatFixedPrecisionNumber,
  formatMoney,
  formatNumberWithDigits,
  setLocaleFormatContext,
} from "@/lib/locale-format"

afterEach(() => {
  setLocaleFormatContext({ appLocale: "auto", displayCurrency: "auto" })
  setExchangeRatesForTests(null)
  vi.restoreAllMocks()
})

it("keeps dollars labelled as dollars until an exchange rate is known", () => {
  setExchangeRatesForTests(null)
  expect(formatMoney(10, { displayCurrency: "EUR" })).toContain("$")
  setExchangeRatesForTests({ EUR: 0.5 })
  const converted = formatMoney(10, { displayCurrency: "EUR" })
  expect(converted).toContain("€")
  expect(converted).toContain("5")
})

describe("locale formatting", () => {
  it("formats money, counts, and fixed decimals in the requested locale", () => {
    expect(formatMoney(1234.5, { sourceCurrency: "USD", displayCurrency: "USD", locale: "en-US" })).toBe("$1,234.50")
    expect(formatCountNumber(1234.56, "en-US")).toBe("1,234.56")
    expect(formatFixedPrecisionNumber(5.1, "en-US")).toBe("5.10")
    expect(formatNumberWithDigits(42.34, 1, "en-US")).toBe("42.3")
    expect(formatNumberWithDigits(134.4, 0, "en-US")).toBe("134")
    expect(formatCompactMoney(34_500)).toBe("$34.5K")
  })

  it("converts money using the active display currency", () => {
    setLocaleFormatContext({ appLocale: "en", displayCurrency: "EUR" })
    setExchangeRatesForTests({ EUR: 0.5 })
    expect(formatMoney(10, { sourceCurrency: "USD", locale: "en-US" })).toBe("€5.00")
  })

  it("reuses formatter instances across calls instead of rebuilding them", () => {
    const locale = "fr-FR"
    const options = { sourceCurrency: "USD" as const, displayCurrency: "USD" as const, locale }
    expect(formatMoney(10, options)).toBe("10,00\u00a0$US")
    expect(formatCountNumber(1234, locale)).toBe("1\u202f234")
    expect(formatNumberWithDigits(42.3, 1, locale)).toBe("42,3")

    const RealNumberFormat = Intl.NumberFormat
    let constructed = 0
    vi.spyOn(Intl, "NumberFormat").mockImplementation(function (
      this: unknown,
      ...args: ConstructorParameters<typeof Intl.NumberFormat>
    ) {
      constructed += 1
      return new RealNumberFormat(...args)
    } as unknown as typeof Intl.NumberFormat)

    expect(formatMoney(20, options)).toBe("20,00\u00a0$US")
    expect(formatCountNumber(5678, locale)).toBe("5\u202f678")
    expect(formatNumberWithDigits(42.3, 1, locale)).toBe("42,3")
    expect(constructed).toBe(0)
  })
})
