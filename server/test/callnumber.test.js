import { test } from "node:test";
import assert from "node:assert/strict";
import { parseMODS, subjectPrecedent } from "../src/catalog.js";
import { callNumberOptions, SUGGESTED_BASIS } from "../src/callnumber.js";

const mods = (r) => `<mods xmlns="http://www.loc.gov/mods/v3" version="3.7">
  <titleInfo><title>${r.title}</title></titleInfo>
  ${r.names || ""}
  ${(r.genres || []).map((g) => `<genre authority="lcgft">${g}</genre>`).join("")}
  ${(r.subjects || []).map((s) => `<subject authority="lcsh">${s}</subject>`).join("")}
  ${r.call ? `<classification authority="lcc">${r.call}</classification>` : ""}
  ${r.extra || ""}
</mods>`;
const sru = (records) => `<?xml version="1.0"?><zs:searchRetrieveResponse xmlns:zs="http://www.loc.gov/zing/srw/"><zs:records>
  ${records.map((r) => `<zs:record><zs:recordData>${mods(r)}</zs:recordData></zs:record>`).join("")}</zs:records></zs:searchRetrieveResponse>`;

const noAuth = async () => null;
const pianoName = '<name type="personal"><namePart>Piano, Renzo</namePart></name>';
const exhib = `${pianoName}<genre>Exhibitions</genre>`;

test("MODS parsing: description, notes, genres, added entries, OCLC", () => {
  const xml = sru([{ title: "Renzo Piano Building Workshop", call: "NA1123.P47 A4 1992",
    names: `<name type="personal" usage="primary"><namePart type="family">Piano</namePart><namePart type="given">Renzo</namePart><namePart type="date">1937-</namePart></name>
      <name type="personal"><namePart>Buchanan, Peter</namePart><namePart type="date">1942-</namePart><role><roleTerm type="text">author of introduction.</roleTerm></role></name>
      <name type="corporate"><namePart>Architectural League of New York</namePart><role><roleTerm type="code" authority="marcrelator">isb</roleTerm></role></name>
      <name type="corporate"><namePart>Columbia University.</namePart><namePart>Graduate School of Architecture</namePart></name>`,
    genres: ["Exhibition catalogs."], subjects: [exhib, "<topic>Architecture, Modern</topic><temporal>20th century</temporal><genre>Exhibitions</genre>"],
    extra: `<genre authority="aat">catalogs</genre><physicalDescription><extent>24 pages :</extent><extent>illustrations ; 38 cm</extent></physicalDescription>
      <note type="statement of responsibility">introduction, Paul S. Byard</note><note>Catalog of an exhibition held at the Istituto italiano di cultura.</note><note>Includes bibliographical references.</note>
      <tableOfContents>Introduction / Paul S. Byard -- Time and place / Peter Buchanan</tableOfContents>
      <identifier type="oclc">ocm26543210</identifier>` }]);
  const [r] = parseMODS(xml);
  assert.equal(r.authorHeading, "Piano, Renzo, 1937-");
  assert.deepEqual(r.addedEntries, ["Buchanan, Peter, 1942- — author of introduction", "Architectural League of New York — issuing body",
                                    "Columbia University. Graduate School of Architecture"]);
  assert.equal(r.physicalDescription, "24 pages : ; illustrations ; 38 cm");
  assert.deepEqual(r.catalogNotes, ["Catalog of an exhibition held at the Istituto italiano di cultura.", "Includes bibliographical references."]);
  assert.equal(r.tableOfContents, "Introduction / Paul S. Byard -- Time and place / Peter Buchanan");
  assert.deepEqual(r.genres, ["Exhibition catalogs"]);
  assert.equal(r.oclcNumber, "26543210");
  assert.equal(r.recordSource, "Library of Congress");
  assert.deepEqual(r.subjects, ["Piano, Renzo -- Exhibitions", "Architecture, Modern -- 20th century -- Exhibitions"]);
});

test("OCLC number from recordInfo", () => {
  const [r] = parseMODS(mods({ title: "X", extra: '<recordInfo><recordIdentifier source="OCoLC">(OCoLC)998877</recordIdentifier></recordInfo>' }));
  assert.equal(r.oclcNumber, "998877");
});

test("subject precedent queries LC SRU and keeps records with a call number", async () => {
  let url = "";
  const fetchText = async (u) => { url = u; return sru([{ title: "A", call: "NA1123 .P47 A4 1989", subjects: [exhib] }, { title: "B" }]); };
  const recs = await subjectPrecedent('Piano, Renzo "x"', { fetchText });
  const q = new URL(url).searchParams;
  assert.equal(q.get("query"), 'dc.subject="Piano, Renzo \\"x\\""');
  assert.equal(q.get("maximumRecords"), "50");
  assert.equal(q.get("recordSchema"), "mods");
  assert.deepEqual(recs, [{ call: "NA1123.P47 A4 1989", subjects: ["Piano, Renzo -- Exhibitions"], genres: [] }]);
});

const book = {
  uid: "me", title: "Renzo Piano Building Workshop", subtitle: "selected projects", year: "1992", authorHeading: "",
  subjectsText: "Architecture, Modern -- 20th century -- Exhibitions | Piano, Renzo -- Exhibitions | Renzo Piano Building Workshop -- Exhibitions",
  genresText: "Exhibition catalogs",
};

test("precedent tally: winning class key, exhibition form cutter, workmark, basis", async () => {
  const lcFor = {
    "Piano, Renzo": [
      ...["NA1123.P47 A4 1989", "NA1123.P47 A4 1990", "NA1123.P47 A4 1984"].map((call) => ({ title: "e", call, subjects: [exhib] })),
      ...["NA1123.P47 B8 1993", "NA1123.P47 A35 1997"].map((call) => ({ title: "m", call, subjects: [`${pianoName}`] })),
      { title: "x", call: "NA2707.P53 A4 2000", subjects: [exhib] },
    ],
    "Architecture, Modern": [{ title: "t", call: "NA680 .F72 2005", subjects: ["<topic>Architecture, Modern</topic>"] }],
  };
  const precedent = async (h) => subjectPrecedent(h, { fetchText: async () => (lcFor[h] ? sru(lcFor[h]) : null) });
  let suggestedFor = null;
  const suggest = async (b, subjects) => { suggestedFor = subjects; return [{ subject: subjects[0], classNumber: "NA1123.P47", rationale: "firm under founder" }]; };
  const library = [
    { uid: "other", title: "Earlier catalog", lcCallNumber: "NA1123.P47 A4 1992", subjectsText: "Piano, Renzo -- Exhibitions", genresText: "Exhibition catalogs" },
    { uid: "local", title: "Mine", lcCallNumber: "NA9999.Z9 1990", callNumberLocal: true, subjectsText: "Piano, Renzo" },
    { uid: "me", lcCallNumber: "NA1123.P47 A4 1992" },
  ];
  const { options, proposed } = await callNumberOptions(book, library, { precedent, suggest, authority: noAuth });
  assert.equal(proposed, 1, "Piano shares 'renzo'/'piano' with the title");
  const piano = options[1];
  assert.equal(piano.classKey, "NA1123.P47");
  assert.equal(piano.count, 6);
  assert.equal(piano.total, 7, "six LC records plus one LC-numbered book in the library; local numbers are ignored");
  assert.equal(piano.number, "NA1123.P47 A4 1992a", "form cutter from exhibition precedent; workmark because 'other' has 1992");
  assert.equal(piano.basis, "Based on 6 LC records for Piano, Renzo and 1 in your library");
  assert.equal(piano.source, "lc");
  const modern = options[0];
  assert.equal(modern.classKey, "NA680", "a single record's author cutter is not the subject's");
  assert.equal(modern.number, "NA680.R46 1992");
  assert.equal(modern.basis, "Based on 1 LC record for Architecture, Modern");
  const firm = options[2];
  assert.deepEqual(suggestedFor, ["Renzo Piano Building Workshop -- Exhibitions"]);
  assert.equal(firm.source, "suggested");
  assert.equal(firm.basis, SUGGESTED_BASIS);
  assert.equal(firm.number, "NA1123.P47 R46 1992", "no exhibition precedent for a suggested number: title cutter");
});

test("only local precedent; offline search and no suggestion leave no number", async () => {
  const library = [{ uid: "a", lcCallNumber: "NA2500 .H3 1980", subjectsText: "Architecture -- Philosophy" }];
  const b = { uid: "me", title: "Thoughts", year: "2001", authorHeading: "Smith, John", subjectsText: "Architecture -- Philosophy|Aesthetics" };
  const failing = async () => { throw new Error("offline"); };
  const { options } = await callNumberOptions(b, library, { precedent: failing, suggest: failing, authority: failing });
  assert.equal(options[0].basis, "Based on 1 book in your library with Architecture");
  assert.equal(options[0].source, "local");
  assert.equal(options[0].number, "NA2500.S65 2001");
  assert.deepEqual([options[1].number, options[1].source], ["", "none"]);
});

test("no subjects: one option from the main entry", async () => {
  const { options, proposed } = await callNumberOptions({ uid: "z", title: "Vision", authorHeading: "Kahn, Louis I., 1901-1974", year: "1975" }, [],
    { precedent: async () => [{ call: "NA737.K32 A4 1970", subjects: [], genres: [] }], suggest: async () => [] });
  assert.equal(proposed, 0);
  assert.equal(options.length, 1);
  assert.equal(options[0].subject, "Kahn, Louis I., 1901-1974");
  assert.equal(options[0].number, "NA737.K32 V57 1975", "a name keeps its cutter from one record; main entry equals the subject, so the title is cuttered");
});

test("subject cutter kept when shared; topical class number alone when cutters are assorted", async () => {
  const b = { uid: "me", title: "Renzo Piano Building Workshop", year: "1992", authorHeading: "", genresText: "Exhibition catalogs",
              subjectsText: "Piano, Renzo -- Exhibitions | Architecture, Modern -- 20th century -- Exhibitions" };
  const lcFor = {
    "Piano, Renzo": ["NA1123.P47 A4 1989", "NA1123.P47 A4 1990", "NA1123.P47 B8 1993", "NA2707.P53 A4 2000"]
      .map((call) => ({ title: "e", call, subjects: [exhib] })),
    "Architecture, Modern": ["NA680 .F72 2005", "NA680 .C87 1996", "NA680 .J46 1977", "NA680 .B35 1960", "NA682.P67 K55 1990"]
      .map((call) => ({ title: "t", call, subjects: ["<topic>Architecture, Modern</topic>"] })),
  };
  const precedent = async (h) => subjectPrecedent(h, { fetchText: async () => sru(lcFor[h]) });
  const { options } = await callNumberOptions(b, [], { precedent, suggest: async () => [], authority: noAuth });
  assert.deepEqual([options[0].classKey, options[0].number, options[0].count], ["NA1123.P47", "NA1123.P47 A4 1992", 3]);
  assert.deepEqual([options[1].classKey, options[1].number, options[1].count, options[1].total], ["NA680", "NA680.R46 1992", 4, 5]);
  const withMain = await callNumberOptions({ ...b, authorHeading: "Buchanan, Peter" }, [], { precedent, suggest: async () => [], authority: noAuth });
  assert.equal(withMain.options[1].number, "NA680.B83 1992");
});
