// Token usage and approximate cost of every Claude call, per library. Prices are list prices in USD per
// million tokens and are approximate; the meter is a guide to where tokens go, not a bill.
import { AsyncLocalStorage } from "node:async_hooks";

export const PRICES = {
  "claude-opus-5-5":   { input: 4,    output: 20,   cacheWrite: 5,     cacheRead: 0.2 },
  "claude-sonnet-5-5": { input: 2,    output: 10,   cacheWrite: 2.5,   cacheRead: 0.1 },
  "claude-haiku-5-5":  { input: 0.1,  output: 0.5,  cacheWrite: 0.125, cacheRead: 0.01 },
  "claude-fable-5-2":  { input: 8,    output: 40,   cacheWrite: 10,    cacheRead: 0.2 },
};
/** USD per web search. */
export const SEARCH_PRICE = 10 / 1000;
export const FEATURES = ["scan", "research", "suggest", "cover", "search", "classNumber", "synopsis"];

export const priceOf = (model) => {
  const m = String(model || "");
  return PRICES[m] || PRICES[Object.keys(PRICES).find((k) => m.startsWith(k)) || "claude-opus-5-5"];
};

/** Approximate cost in USD of one usage row { model, input, output, cacheRead, cacheWrite, searches }. */
export function costOf(row) {
  const p = priceOf(row.model);
  return ((row.input || 0) * p.input + (row.output || 0) * p.output + (row.cacheWrite || 0) * p.cacheWrite
          + (row.cacheRead || 0) * p.cacheRead) / 1e6 + (row.searches || 0) * SEARCH_PRICE;
}

/** The counts the API reports in `message.usage`, in the meter's field names. */
export function fromAPIUsage(u = {}) {
  return { input: u.input_tokens || 0, output: u.output_tokens || 0, cacheRead: u.cache_read_input_tokens || 0,
           cacheWrite: u.cache_creation_input_tokens || 0, searches: u.server_tool_use?.web_search_requests || 0 };
}

const blank = () => ({ calls: 0, input: 0, output: 0, cacheRead: 0, cacheWrite: 0, searches: 0, cost: 0 });
const add = (t, r) => {
  t.calls++; for (const k of ["input", "output", "cacheRead", "cacheWrite", "searches"]) t[k] += r[k] || 0;
  t.cost += costOf(r);
};
const monthKey = (ms) => new Date(ms).toISOString().slice(0, 7);

function summarize(rows, label) {
  const total = blank(), features = {};
  for (const r of rows) { add(total, r); add(features[r.feature] ||= blank(), r); }
  const per = (f) => (features[f]?.calls ? features[f].cost / features[f].calls : null);
  return { label, total, features, perLookup: per("research"), perScan: per("scan") };
}

/**
 * Totals for this month, last month and all time (UTC months). `rows` are
 * { at, feature, model, input, output, cacheRead, cacheWrite, searches }.
 */
export function aggregate(rows, now = Date.now()) {
  const d = new Date(now);
  const thisMonth = monthKey(now);
  const lastMonth = monthKey(Date.UTC(d.getUTCFullYear(), d.getUTCMonth() - 1, 15));
  return {
    periods: {
      thisMonth: summarize(rows.filter((r) => monthKey(r.at) === thisMonth), thisMonth),
      lastMonth: summarize(rows.filter((r) => monthKey(r.at) === lastMonth), lastMonth),
      allTime: summarize(rows, "all"),
    },
    prices: PRICES,
    searchPrice: SEARCH_PRICE,
  };
}

// Which library a Claude call is made for, set by the request handler.
const context = new AsyncLocalStorage();
export const withLibrary = (libraryId, fn) => context.run({ libraryId }, fn);

let recorder = null;
/** The server sets this to store rows; tests can set their own. */
export const setUsageRecorder = (fn) => { recorder = fn; };

export function recordUsage(feature, model, apiUsage) {
  const libraryId = context.getStore()?.libraryId;
  if (!recorder || !libraryId) return;
  try { recorder({ libraryId, at: Date.now(), feature, model, ...fromAPIUsage(apiUsage) }); }
  catch (e) { console.warn("usage not recorded:", e.message); }
}
