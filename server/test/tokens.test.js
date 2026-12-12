// Token-saving features: usage meter, local Ask ranking, shared research cache, HathiTrust, LC authority 053.
import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { costOf, aggregate, fromAPIUsage, recordUsage, setUsageRecorder, withLibrary } from "../src/usage.js";
import { rankForAsk, ASK_LIMIT } from "../src/ask.js";
import { parseMARCXML, hathiTrust, researchKey, cachedResearch, researchCache } from "../src/catalog.js";
import { parse053, authorityClassNumber, callNumberOptions } from "../src/callnumber.js";

const near = (a, b) => assert.ok(Math.abs(a - b) < 1e-9, `${a} ≉ ${b}`);

test("cost: per-model prices, cache and web searches", () => {
  near(costOf({ model: "claude-opus-5-5", input: 1e6, output: 1e6 }), 24);
  near(costOf({ model: "claude-haiku-5-5", input: 1e6, output: 1e6, cacheRead: 1e6, cacheWrite: 1e6 }), 0.1 + 0.5 + 0.01 + 0.125);
  near(costOf({ model: "claude-opus-5-5", searches: 3 }), 0.03);
  near(costOf({ model: "something-new", input: 1e6 }), 4);       // unknown → Opus prices
  assert.deepEqual(fromAPIUsage({ input_tokens: 5, output_tokens: 7, cache_read_input_tokens: 2, cache_creation_input_tokens: 3,
                                  server_tool_use: { web_search_requests: 1 } }),
                   { input: 5, output: 7, cacheRead: 2, cacheWrite: 3, searches: 1 });
});

test("usage: aggregation by month and feature, averages", () => {
  const now = Date.UTC(2026, 11, 12);
  const rows = [
    { at: Date.UTC(2026, 11, 2), feature: "research", model: "claude-opus-5-5", input: 1e6, output: 0, searches: 2 },
    { at: Date.UTC(2026, 11, 3), feature: "research", model: "claude-opus-5-5", input: 0, output: 1e5, searches: 0 },
    { at: Date.UTC(2026, 11, 4), feature: "search", model: "claude-haiku-5-5", input: 2e6, output: 0 },
    { at: Date.UTC(2026, 10, 20), feature: "scan", model: "claude-opus-5-5", input: 0, output: 1e6 },
    { at: Date.UTC(2025, 0, 1), feature: "scan", model: "claude-opus-5-5", input: 1e6, output: 0 },
  ];
  const u = aggregate(rows, now);
  const m = u.periods.thisMonth;
  assert.equal(m.label, "2026-12");
  assert.equal(m.total.calls, 3);
  near(m.features.research.cost, 4 + 0.02 + 2);
  assert.equal(m.features.research.searches, 2);
  near(m.perLookup, (4 + 0.02 + 2) / 2);
  assert.equal(m.perScan, null);
  near(m.features.search.cost, 0.2);
  assert.equal(u.periods.lastMonth.label, "2026-11");
  near(u.periods.lastMonth.perScan, 20);
  assert.equal(u.periods.allTime.total.calls, 5);
  // January rolls back to December of the year before.
  assert.equal(aggregate([], Date.UTC(2027, 0, 5)).periods.lastMonth.label, "2026-12");
});

test("usage: recorded only inside a library context", async () => {
  const got = [];
  setUsageRecorder((r) => got.push(r));
  recordUsage("search", "claude-haiku-5-5", { input_tokens: 10, output_tokens: 2 });
  await withLibrary("lib1", async () => { await Promise.resolve(); recordUsage("search", "claude-haiku-5-5", { input_tokens: 10, output_tokens: 2 }); });
  setUsageRecorder(null);
  assert.equal(got.length, 1);
  assert.equal(got[0].libraryId, "lib1");
  assert.equal(got[0].input, 10);
});

test("usage and research cache: database round trip", async () => {
  process.env.DATA_DIR = fs.mkdtempSync(path.join(os.tmpdir(), "sm-test-"));
  const db = await import("../src/db.js");
  db.addUsage({ libraryId: "L", at: Date.now(), feature: "scan", model: "claude-opus-5-5", input: 100, output: 50, cacheRead: 0, cacheWrite: 0, searches: 0 });
  db.addUsage({ libraryId: "M", at: Date.now(), feature: "scan", model: "claude-opus-5-5", input: 1, output: 1, cacheRead: 0, cacheWrite: 0, searches: 0 });
  const rows = db.usageRows("L");
  assert.equal(rows.length, 1);
  assert.equal(rows[0].output, 50);
  assert.equal(aggregate(rows).periods.thisMonth.features.scan.calls, 1);

  assert.equal(db.researchCacheGet("isbn:9780394421957"), null);
  db.researchCachePut("isbn:9780394421957", { title: "The death and life of great American cities" });
  assert.equal(db.researchCacheGet("isbn:9780394421957").title, "The death and life of great American cities");
  db.researchCachePut("isbn:9780394421957", { title: "Updated" });
  assert.equal(db.researchCacheGet("isbn:9780394421957").title, "Updated");
});

test("research cache: keys and reuse", async () => {
  assert.equal(researchKey({ isbn: "978-0-394-42195-7", title: "x" }), "isbn:9780394421957");
  assert.equal(researchKey({ title: "Le Corbusier: Œuvre complète!", authors: ["Willy Boesiger"] }), "t:le corbusier uvre complete|boesiger");
  assert.equal(researchKey({ title: "Vision", authors: ["Kahn, Louis I."] }), "t:vision|kahn");
  const store = new Map();
  researchCache.get = (k) => store.get(k) || null;
  researchCache.put = (k, r) => store.set(k, r);
  let calls = 0;
  const research = async () => { calls++; return { title: "Vision", isbn: "9780000000001" }; };
  await cachedResearch({ title: "Vision", authors: ["Louis Kahn"] }, {}, research);
  await cachedResearch({ title: "Vision", authors: ["Louis Kahn"] }, {}, research);
  assert.equal(calls, 1);
  assert.ok(store.has("isbn:9780000000001"), "also cached under the ISBN it found");
  researchCache.get = () => null; researchCache.put = () => {};
});

const marcFixture = `<?xml version="1.0" encoding="UTF-8"?>
<collection xmlns="http://www.loc.gov/MARC21/slim"><record>
  <leader>00000cam a2200000 a 4500</leader>
  <controlfield tag="001">001234</controlfield>
  <datafield tag="010" ind1=" " ind2=" "><subfield code="a">   61006022 </subfield></datafield>
  <datafield tag="020" ind1=" " ind2=" "><subfield code="a">9780394421957 (hardcover)</subfield></datafield>
  <datafield tag="035" ind1=" " ind2=" "><subfield code="a">(OCoLC)500754</subfield></datafield>
  <datafield tag="050" ind1="0" ind2="0"><subfield code="a">HT167</subfield><subfield code="b">.J3</subfield></datafield>
  <datafield tag="100" ind1="1" ind2=" "><subfield code="a">Jacobs, Jane,</subfield><subfield code="d">1916-2006.</subfield></datafield>
  <datafield tag="245" ind1="1" ind2="4"><subfield code="a">The death and life of great American cities.</subfield></datafield>
  <datafield tag="260" ind1=" " ind2=" "><subfield code="a">New York :</subfield><subfield code="b">Random House,</subfield><subfield code="c">[1961]</subfield></datafield>
  <datafield tag="300" ind1=" " ind2=" "><subfield code="a">458 p.</subfield><subfield code="c">22 cm.</subfield></datafield>
  <datafield tag="650" ind1=" " ind2="0"><subfield code="a">City planning</subfield><subfield code="z">United States.</subfield></datafield>
  <datafield tag="650" ind1=" " ind2="7"><subfield code="a">Stadtplanung</subfield><subfield code="2">gnd</subfield></datafield>
</record></collection>`;

test("HathiTrust: MARCXML parse", () => {
  const [r] = parseMARCXML(marcFixture);
  assert.equal(r.title, "The death and life of great American cities");
  assert.equal(r.authorHeading, "Jacobs, Jane, 1916-2006");
  assert.equal(r.lcCallNumber, "HT167.J3");
  assert.equal(r.callNumberSource, "Library of Congress");
  assert.equal(r.isbn, "9780394421957");
  assert.equal(r.lccn, "61006022");
  assert.equal(r.oclcNumber, "500754");
  assert.equal(r.publisher, "Random House");
  assert.equal(r.year, "1961");
  assert.deepEqual(r.subjects, ["City planning -- United States"]);   // LCSH only (ind2 0)
});

test("HathiTrust: lookup by ISBN, must match the identified book", async () => {
  const urls = [];
  const fetchText = async (url) => { urls.push(url); return JSON.stringify({ records: { "001234": { recordURL: "https://catalog.hathitrust.org/Record/001234", "marc-xml": marcFixture } } }); };
  const r = await hathiTrust({ isbns: ["9780394421957"] }, { title: "The death and life of great American cities", authors: ["Jane Jacobs"] }, { fetchText });
  assert.equal(r.lcCallNumber, "HT167.J3");
  assert.equal(r.catalogURL, "https://catalog.hathitrust.org/Record/001234");
  assert.match(urls[0], /\/api\/volumes\/full\/isbn\/9780394421957\.json$/);
  const wrong = await hathiTrust({ isbns: ["9780394421957"] }, { title: "Vision", authors: ["Kahn"] }, { fetchText });
  assert.equal(wrong, null);
});

test("Ask: local ranking sends at most 100 books, best matches included, original order kept", () => {
  const books = Array.from({ length: 400 }, (_, i) => ({ uid: `b${i}`, title: `Filler volume ${i}`, subjectsText: "Poetry" }));
  books[350] = { uid: "h1", title: "Public housing in New Haven", subjectsText: "Public housing -- Connecticut -- New Haven" };
  books[120] = { uid: "h2", title: "Something else", subjectsText: "Public housing -- United States" };   // same heading, no title word
  books[200] = { uid: "h3", title: "Gardens", authorsText: "Housing, Ann" };
  const picked = rankForAsk("books about public housing", books);
  assert.equal(picked.length, ASK_LIMIT);
  const ids = picked.map((b) => b.uid);
  for (const id of ["h1", "h2", "h3"]) assert.ok(ids.includes(id), id);
  const idx = (u) => books.findIndex((b) => b.uid === u);
  assert.deepEqual(ids.map(idx), ids.map(idx).slice().sort((a, b) => a - b));
  assert.equal(rankForAsk("anything", books.slice(0, 80)).length, 80);   // small catalogs go whole
});

const authorityFixture = (a, b) => `<?xml version="1.0"?><record xmlns="http://www.loc.gov/MARC21/slim">
  <datafield tag="010" ind1=" " ind2=" "><subfield code="a">sh 85026419</subfield></datafield>
  <datafield tag="053" ind1=" " ind2="0"><subfield code="a">${a}</subfield>${b ? `<subfield code="b">${b}</subfield>` : ""}<subfield code="c">Architecture</subfield></datafield>
  <datafield tag="150" ind1=" " ind2=" "><subfield code="a">Architecture, Modern</subfield></datafield></record>`;

test("053: parse authority record", () => {
  assert.deepEqual(parse053(authorityFixture("NA680", "")), { classNumber: "NA680", rangeEnd: "", caption: "Architecture" });
  assert.equal(parse053(authorityFixture("NA9000", "NA9428")).rangeEnd, "NA9428");
  assert.equal(parse053("<record/>"), null);
});

test("053: label lookup follows id.loc.gov, falls back to names", async () => {
  const seen = [];
  const fetchURL = async (url) => {
    seen.push(url);
    if (url.includes("/subjects/label/")) return { status: 404, headers: new Headers(), text: "" };
    if (url.includes("/names/label/")) return { status: 302, headers: new Headers({ "x-uri": "http://id.loc.gov/authorities/names/n79021164" }), text: "" };
    if (url.endsWith("n79021164.marcxml.xml")) return { status: 200, headers: new Headers(), text: authorityFixture("PS3545.H16", "") };
    return null;
  };
  const a = await authorityClassNumber("Wharton, Edith, 1862-1937", { fetchURL });
  assert.equal(a.classNumber, "PS3545.H16");
  assert.equal(a.uri, "http://id.loc.gov/authorities/names/n79021164");
  assert.match(seen[0], /subjects\/label\/Wharton%2C%20Edith/);
});

test("call numbers: authority 053 used before Claude", async () => {
  let asked = 0;
  const book = { uid: "a", title: "Modern buildings", authorHeading: "Smith, John", year: "1990", subjectsText: "Architecture, Modern" };
  const { options } = await callNumberOptions(book, [], {
    precedent: async () => [],
    authority: async () => ({ classNumber: "NA680", rangeEnd: "", caption: "", uri: "x" }),
    suggest: async () => { asked++; return []; },
  });
  assert.equal(asked, 0);
  assert.equal(options[0].source, "authority");
  assert.equal(options[0].number, "NA680.S65 1990");
  assert.match(options[0].basis, /LC authority record/);
});
