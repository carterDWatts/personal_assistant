import MarkdownIt from "./vendor/markdown-it/markdown-it.esm.min.mjs";

const markdown = new MarkdownIt({ html: false, linkify: true, breaks: true });
markdown.validateLink = (url) => /^https?:\/\//i.test(url);

const rules = markdown.renderer.rules;
rules.link_open = (tokens, index, options, env, renderer) => {
  tokens[index].attrSet("target", "_blank");
  tokens[index].attrSet("rel", "noopener noreferrer");
  return renderer.renderToken(tokens, index, options);
};

// A reply may refer to an external image. Fetch it only if the reader opens it.
rules.image = (tokens, index, options, env, renderer) => {
  const token = tokens[index];
  const alt = renderer.renderInlineAsText(token.children, options, env);
  const escape = markdown.utils.escapeHtml;
  return `<a href="${escape(token.attrGet("src"))}" target="_blank" rel="noopener noreferrer">${escape(alt || "Image")}</a>`;
};

rules.table_open = () => '<div class="table-scroll"><table>';
rules.table_close = () => "</table></div>\n";
// Keep alignment from the table delimiter row under the site's strict style policy.
rules.th_open = rules.td_open = (tokens, index) => {
  const token = tokens[index];
  const style = token.attrGet("style");
  const align = { "text-align:right": "right", "text-align:center": "center" }[style];
  return align ? `<${token.tag} class="align-${align}">` : `<${token.tag}>`;
};

export function formatReply(text) {
  return markdown.render(text);
}
