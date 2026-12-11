// Claude features for the web companion: natural-language catalog search, cover reading, and
// catalog research with web search. Uses the official Anthropic SDK; the key stays on the server.
import Anthropic from "@anthropic-ai/sdk";

const MODEL = process.env.CLAUDE_MODEL || "claude-opus-5-5";
let client = null;
export const claudeAvailable = () => !!(process.env.ANTHROPIC_API_KEY || process.env.ANTHROPIC_AUTH_TOKEN);
const getClient = () => (client ||= new Anthropic());

export class ClaudeUnavailable extends Error {}

/** One request with server-side refusal fallback; returns the full message. */
async function create(params) {
  if (!claudeAvailable()) throw new ClaudeUnavailable("The server has no Claude API key configured (ANTHROPIC_API_KEY).");
  const message = await getClient().beta.messages.create({
    model: MODEL,
    betas: ["server-side-fallback-2026-07-01"],
    fallbacks: "default",
    ...params,
  });
  if (message.stop_reason === "refusal") throw new Error("The request was declined.");
  return message;
}

const lastText = (message) => {
  const texts = message.content.filter((b) => b.type === "text");
  return texts.length ? texts[texts.length - 1].text : "";
};

function parseStructured(message) {
  if (message.stop_reason === "max_tokens") throw new Error("The response was cut off.");
  return JSON.parse(lastText(message));
}

// MARK: Natural-language search

const searchSchema = {
  type: "object",
  properties: {
    interpretation: { type: "string" },
    results: { type: "array", items: { type: "object", properties: { index: { type: "integer" }, reason: { type: "string" } },
                                       required: ["index", "reason"], additionalProperties: false } },
  },
  required: ["interpretation", "results"],
  additionalProperties: false,
};

/** `catalog` is one numbered line per book; returns { interpretation, results: [{ index, reason }] }. */
export async function askCatalog(query, catalog) {
  const message = await create({
    max_tokens: 8000,
    system: [
      { type: "text", text:
        "You search a private library catalog for its owner. Each line is one book: number | title | authors | date | " +
        "LC call number | subjects | edition/publisher | shelf address | spine description | notes. Answer the owner's " +
        "request by returning the numbers of the books that match, best first (at most 40), with a short reason for " +
        "each. Interpret the request generously: topics, people, places, periods, physical descriptions (\"the thick " +
        "red one\"), locations (\"on bookcase B\"), and related subjects all count. Use your knowledge of the books " +
        "themselves, not just the words in the catalog. If nothing matches, return an empty list. In interpretation, " +
        "restate in a few words what you searched for." },
      { type: "text", text: "CATALOG\n" + catalog, cache_control: { type: "ephemeral" } },
    ],
    output_config: { effort: "low", format: { type: "json_schema", schema: searchSchema } },
    messages: [{ role: "user", content: query }],
  });
  return parseStructured(message);
}

// MARK: Cover reading

const coverSchema = {
  type: "object",
  properties: {
    title: { type: "string" }, subtitle: { type: "string" }, authors: { type: "array", items: { type: "string" } },
    publisher: { type: "string" }, edition: { type: "string" }, isbn: { type: "string" }, year: { type: "string" },
    notes: { type: "string" }, confidence: { type: "number" },
  },
  required: ["title", "subtitle", "authors", "publisher", "edition", "isbn", "year", "notes", "confidence"],
  additionalProperties: false,
};

export async function readCover(base64, mediaType) {
  const message = await create({
    max_tokens: 4000,
    output_config: { effort: "medium", format: { type: "json_schema", schema: coverSchema } },
    messages: [{ role: "user", content: [
      { type: "image", source: { type: "base64", media_type: mediaType, data: base64 } },
      { type: "text", text: "This is a photo of a book's cover, title page, or copyright page. Identify the book and, as " +
        "precisely as the image allows, the edition: title, subtitle, authors (display form), publisher, edition statement, " +
        "year, and ISBN if printed (digits only). Use notes for anything that distinguishes the edition (series, format, " +
        "printing). Leave unknown fields empty." },
    ] }],
  });
  return parseStructured(message);
}

// MARK: Research with web search

const LIBRARIAN = `You are a professional cataloger at the Library of Congress. Given clues read from a book's spine (or cover) \
in a private library, find the authoritative bibliographic record for the exact edition on the shelf and record it with the \
record_catalog_entry tool.

Research order:
1. The Library of Congress catalog (catalog.loc.gov, lccn.loc.gov). Prefer its LC call number (MARC 050), subject headings \
(LCSH, 650/651), main entry (100) and edition (250).
2. WorldCat and other national or university library catalogs, including records that carry an LC call number assigned by another library.
3. The publisher's Cataloging-in-Publication data (often shown on publisher or Google Books pages).
4. Open Library, Google Books and booksellers (including Amazon listings that appear in search results) for ISBN, edition statement, publisher and date.

Identify the edition: use the publisher, series design, colors and typography described on the spine to choose among editions. \
Give the ISBN of that edition when it can be determined.

Follow LC conventions exactly:
- Call number as displayed in the LC catalog from MARC 050, e.g. "HT167.J3 1961" or "PS3545.H16 Z46 1990". Never invent one \
silently. If no catalog provides a call number, construct one from the LC Classification schedules and Cutter table and set \
call_number_source to "Proposed (LC-style)".
- Subject headings in LCSH form with " -- " between subdivisions, e.g. "City planning -- United States".
- author_heading in LC name-authority form, e.g. "Jacobs, Jane, 1916-2006".
- Never fabricate an ISBN or LCCN; leave a field empty if you cannot verify it.
Set found to false only if you cannot identify the book at all.`;

const recordTool = {
  name: "record_catalog_entry",
  description: "Record the bibliographic data for the book, following Library of Congress conventions. Call this exactly once, when research is complete.",
  strict: true,
  input_schema: {
    type: "object",
    properties: {
      found: { type: "boolean" }, title: { type: "string" }, subtitle: { type: "string" },
      authors: { type: "array", items: { type: "string" } }, author_heading: { type: "string" },
      edition: { type: "string" }, place: { type: "string" }, publisher: { type: "string" }, year: { type: "string" },
      isbn: { type: "string" }, lccn: { type: "string" }, lc_call_number: { type: "string" },
      call_number_source: { type: "string", enum: ["Library of Congress", "WorldCat", "Other library catalog", "Publisher CIP",
                                                     "Open Library", "Proposed (LC-style)", "None"] },
      subjects: { type: "array", items: { type: "string" } }, catalog_url: { type: "string" }, confidence: { type: "number" },
    },
    required: ["found", "title", "subtitle", "authors", "author_heading", "edition", "place", "publisher", "year", "isbn",
               "lccn", "lc_call_number", "call_number_source", "subjects", "catalog_url", "confidence"],
    additionalProperties: false,
  },
};

export async function researchBook(clues, partial = {}) {
  if (!claudeAvailable()) return null;
  let prompt = `Book to catalog:\nTitle (as read): ${clues.title || ""}\n`;
  if (clues.authors?.length) prompt += `Author(s): ${clues.authors.join("; ")}\n`;
  if (clues.publisher) prompt += `Publisher on spine: ${clues.publisher}\n`;
  if (clues.spineText) prompt += `Full spine text: ${clues.spineText}\n`;
  if (clues.designNotes) prompt += `Spine design: ${clues.designNotes}\n`;
  if (clues.isbn) prompt += `ISBN: ${clues.isbn}\n`;
  if (partial.isbn || partial.lccn || partial.lcCallNumber) {
    prompt += `\nAlready found (verify and complete): ISBN ${partial.isbn || ""}, LCCN ${partial.lccn || ""}, call number ` +
      `${partial.lcCallNumber || ""} from ${partial.callNumberSource || ""}, publisher ${partial.publisher || ""}, year ${partial.year || ""}\n`;
  }

  const messages = [{ role: "user", content: prompt }];
  for (let i = 0; i < 4; i++) {
    const message = await create({
      max_tokens: 16000,
      system: LIBRARIAN,
      output_config: { effort: "medium" },
      tools: [
        { type: "web_search_20260209", name: "web_search", max_uses: 6 },
        { type: "web_fetch_20260209", name: "web_fetch", max_uses: 4 },
        recordTool,
      ],
      tool_choice: { type: "auto" },
      messages,
    });
    const call = message.content.find((b) => b.type === "tool_use" && b.name === "record_catalog_entry");
    if (call) {
      const x = call.input;
      if (!x.found) return null;
      const source = x.call_number_source || "None";
      return {
        title: x.title, subtitle: x.subtitle, authors: x.authors || [], authorHeading: x.author_heading, edition: x.edition,
        place: x.place, publisher: x.publisher, year: x.year, isbn: x.isbn, lccn: x.lccn,
        lcCallNumber: source === "None" ? "" : x.lc_call_number, callNumberSource: source === "None" ? "" : source,
        subjects: x.subjects || [], catalogURL: x.catalog_url, sources: ["Claude research (web)"],
      };
    }
    if (message.stop_reason !== "pause_turn") return null;
    // Server-side tools paused a long turn; send it back as-is so the server resumes.
    messages.splice(1, messages.length - 1, { role: "assistant", content: message.content });
  }
  return null;
}

// MARK: Suggesting possible books

const suggestTool = {
  name: "record_possible_books",
  description: "Record the books that best fit the description, most likely first. Call this exactly once.",
  strict: true,
  input_schema: {
    type: "object",
    properties: {
      books: { type: "array", items: { type: "object", properties: {
        title: { type: "string" }, subtitle: { type: "string" },
        authors: { type: "array", items: { type: "string" }, description: "Authors, or editors / the issuing institution for catalogues" },
        publisher: { type: "string" }, year: { type: "string" }, isbn: { type: "string" }, notes: { type: "string" },
      }, required: ["title", "subtitle", "authors", "publisher", "year", "isbn", "notes"], additionalProperties: false } },
    },
    required: ["books"],
    additionalProperties: false,
  },
};

/** Up to five real books that fit a partial description (useful for exhibition catalogues and the like). */
export async function suggestBooks({ title, authors, publisher, keywords, isbn }) {
  if (!claudeAvailable()) return [];
  const desc = [title && `Title (may be partial): ${title}`, authors?.length && `Author/editor: ${authors.join("; ")}`,
                publisher && `Publisher: ${publisher}`, isbn && `ISBN: ${isbn}`, keywords && `Other details: ${keywords}`].filter(Boolean).join("\n");
  const messages = [{ role: "user", content: `A book in a private library, described by its owner:\n${desc}\n\nFind the real published books that fit, ` +
    "using library catalogs (Library of Congress, WorldCat), publisher and museum sites, and booksellers. For exhibition catalogues, " +
    "list the institution or editors as authors and include the exhibition year. Give exact titles as published. Up to five, most likely first; " +
    "use notes for what distinguishes each (edition, exhibition venue, format). Never invent a book or an ISBN." }];
  for (let i = 0; i < 3; i++) {
    const message = await create({
      max_tokens: 8000,
      output_config: { effort: "medium" },
      tools: [{ type: "web_search_20260209", name: "web_search", max_uses: 5 }, suggestTool],
      tool_choice: { type: "auto" },
      messages,
    });
    const call = message.content.find((b) => b.type === "tool_use" && b.name === "record_possible_books");
    if (call) return (call.input.books || []).slice(0, 5);
    if (message.stop_reason !== "pause_turn") return [];
    messages.splice(1, messages.length - 1, { role: "assistant", content: message.content });
  }
  return [];
}
