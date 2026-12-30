import { afterEach, expect, it } from "vitest"
import { setExchangeRatesForTests } from "@/lib/exchange-rates"
import { formatMoney } from "@/lib/locale-format"

afterEach(() => setExchangeRatesForTests(null))

it("keeps dollars labelled as dollars until an exchange rate is known", () => {
  setExchangeRatesForTests(null)
  expect(formatMoney(10, { displayCurrency: "EUR" })).toContain("$")
  setExchangeRatesForTests({ EUR: 0.5 })
  const converted = formatMoney(10, { displayCurrency: "EUR" })
  expect(converted).toContain("€")
  expect(converted).toContain("5")
})
