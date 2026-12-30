"use strict";

// These are illustrative numbers. The site never queries a local QuotaBar app.
const examples = {
  claude:       ["Claude", 63, "Session", "2h 11m", "Weekly", 82],
  codex:        ["Codex", 18, "Session", "1h 25m", "Weekly", 59],
  "opencode-go":["OpenCode Go", 76, "Session", "3h 42m", "Monthly", 38],
  copilot:      ["Copilot", 46, "Credits", "12 days", "Chat", 73],
  devin:        ["Devin", 35, "Weekly", "3d 4h", "Daily", 25],
  zai:          ["Z.ai", 91, "Session", "4h 16m", "Weekly", 68],
};

const byId = (id) => document.getElementById(id);
const theme = byId("theme");
const prefersDark = window.matchMedia("(prefers-color-scheme: dark)");
let savedTheme;
try {
  savedTheme = localStorage.getItem("quotabar.site.theme");
} catch {
  // The switch still works in browsers with storage disabled.
}
function setTheme(dark) {
  document.documentElement.dataset.theme = dark ? "dark" : "light";
  theme.setAttribute("aria-pressed", String(dark));
}
setTheme(savedTheme ? savedTheme === "dark" : prefersDark.matches);
theme.hidden = false;
theme.addEventListener("click", () => {
  setTheme(theme.getAttribute("aria-pressed") !== "true");
  savedTheme = document.documentElement.dataset.theme;
  try {
    localStorage.setItem("quotabar.site.theme", savedTheme);
  } catch {
    // Remember the preference for this page only.
  }
});
prefersDark.addEventListener?.("change", ({matches}) => {
  if (!savedTheme) setTheme(matches);
});

for (let tick = 1; tick < 20; tick++) {
  const mark = document.createElementNS("http://www.w3.org/2000/svg", "path");
  mark.setAttribute("d", tick % 5 ? "M3 160h8" : "M3 160h17");
  mark.setAttribute("transform", "rotate(" + (9 * tick) + " 160 160)");
  byId("ticks").append(mark);
}
const providers = document.querySelector(".providers");
function preview(input) {
  const [name, remaining, scope, reset, other, percent] = examples[input.value];
  const icon = input.parentElement.querySelector("img");
  byId("sample-icon").src = icon.src;
  byId("sample-name").textContent = name;
  byId("remaining").textContent = remaining;
  byId("scope").textContent = scope + " left";
  byId("fill").setAttribute("stroke-dasharray", remaining + " 100");
  byId("demo").style.setProperty("--accent", getComputedStyle(input.parentElement).backgroundColor);
  byId("reset").textContent = reset;
  byId("metric").textContent = other + " left";
  byId("other").textContent = percent + "%";
  byId("readout").textContent = [name + " sample.", remaining + "% of " + scope.toLowerCase() +
    " left.", "Resets in " + reset + ".", percent + "% of " + other.toLowerCase() + " limit left."].join(" ");
}
providers.hidden = false;
document.querySelector(".hint").hidden = false;
providers.addEventListener("change", (event) => preview(event.target));
preview(providers.querySelector("input:checked"));
