import { doesNotMatch, match } from "node:assert/strict";
import { formatReply } from "../../web/markdown.js";

Deno.test("written replies render structured text and preserve code verbatim", () => {
  const html = formatReply([
    "## Tomorrow", "", "1. **First**", "   - *Nested*", "",
    "> Bring the `notes`.", "", "| A | B |", "|---|---:|", "| one | two |", "",
    "```html", "<em>literal</em>", "```",
  ].join("\n"));
  for (const expected of [
    /<h2>Tomorrow<\/h2>/, /<ol>[\s\S]*<strong>First<\/strong>[\s\S]*<ul>[\s\S]*<em>Nested<\/em>/,
    /<blockquote>[\s\S]*<code>notes<\/code>/, /<td class="align-right">two<\/td>/,
    /<pre><code class="language-html">&lt;em&gt;literal&lt;\/em&gt;\n<\/code><\/pre>/,
  ]) match(html, expected);
});

Deno.test("reply markup cannot create active HTML or fetch external images", () => {
  const html = formatReply([
    "<button>literal text</button>", "[invalid](data:text/plain,test)",
    "[relative](/logout)", "![image & caption](https://example.org/image.png)",
    "https://example.org/notes",
  ].join("\n\n"));
  match(html, /&lt;button&gt;literal text&lt;\/button&gt;/);
  match(html, /href="https:\/\/example.org\/image.png"[^>]*>image &amp; caption<\/a>/);
  match(html, /href="https:\/\/example.org\/notes" target="_blank" rel="noopener noreferrer"/);
  doesNotMatch(html, /<button|<img|href="(?:data:|\/logout)/);
});
