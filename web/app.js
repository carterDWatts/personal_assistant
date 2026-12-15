import { formatReply } from "./markdown.js";

const $ = (id) => document.getElementById(id);
const welcome = $("welcome"), chat = $("chat"), messages = $("messages"), scroller = $("scroller");
const field = $("text"), send = $("send"), stop = $("stop"), feedback = $("feedback");
let device = localStorage.getItem("bunny-device");
if (!device) { device = crypto.randomUUID(); localStorage.setItem("bunny-device", device); }

let active = null, cursor = 0, bubble = null, sending = false, online = true, signedIn = false;
let pending = null, refresh = true, revision = 0, timer, polling = false;
const friendly = {
  account_denied: "This Google account doesn’t have access to Bunny Man.",
  device_denied: "Access for this browser has been revoked.",
  conversation_busy: "Bunny Man is answering another message. Your draft is here.",
  unavailable: "Can’t reach Bunny Man. Reconnecting…",
};

async function api(action, args = {}) {
  const response = await fetch("/api", {method:"POST", headers:{"Content-Type":"application/json"},
    body:JSON.stringify({action, device_id:device, args}), signal:AbortSignal.timeout(20000)});
  const data = await response.json();
  if (!response.ok) {
    if (response.status === 401 || response.status === 403) showWelcome(friendly[data.error] || (signedIn ? "Sign in to continue our conversation." : ""));
    throw new Error(friendly[data.error] || (response.status >= 500 ? friendly.unavailable : "The request couldn’t be completed."));
  }
  return data;
}
function showWelcome(reason) {
  signedIn = false;
  revision++;
  clearTimeout(timer);
  active = bubble = pending = null;
  refresh = true;
  messages.replaceChildren();
  field.value = "";
  chat.hidden = true;
  welcome.hidden = false;
  $("auth-status").textContent = reason;
}
function controls() {
  stop.hidden = !active;
  send.hidden = Boolean(active);
  send.disabled = sending || !online || !field.value.trim();
}
function status(text) { feedback.textContent = text; }
function nearBottom() { return scroller.scrollHeight - scroller.scrollTop - scroller.clientHeight < 96; }
function bottom() { scroller.scrollTop = scroller.scrollHeight; }
// Preserve the user's original text while making URLs clickable.
function linkedText(text) {
  const content = document.createDocumentFragment();
  const links = /\[([^\]\n]+)\]\((https?:\/\/[^\s)]+)\)|(https?:\/\/[^\s<>]+)/gi;
  let offset = 0;
  for (const match of text.matchAll(links)) {
    const url = match[2] || match[3].replace(/[.,!?)]+$/, "");
    const label = match[1] || url;
    const anchor = document.createElement("a");
    anchor.href = url; anchor.textContent = label;
    anchor.target = "_blank"; anchor.rel = "noopener noreferrer";
    content.append(text.slice(offset, match.index), anchor);
    offset = match.index + (match[1] ? match[0].length : url.length);
  }
  content.append(text.slice(offset));
  return content;
}
function message(role, text) {
  messages.querySelector(".empty")?.remove();
  const row = document.createElement("div");
  row.className = "message " + role;
  row.setAttribute("aria-label", role === "user" ? "You" : "Bunny Man");
  const body = document.createElement("div");
  if (role === "assistant") {
    const img = document.createElement("img");
    img.className = "mark"; img.alt = ""; img.src = "/bunny.png";
    row.append(img);
    body.className = "reply-body";
    body.innerHTML = formatReply(text);
  } else {
    body.append(linkedText(text));
  }
  row.append(body);
  messages.append(row);
  return body;
}
function history(rows) {
  const follow = !messages.childElementCount || nearBottom();
  messages.replaceChildren();
  bubble = null;
  for (const row of rows) {
    if (!["user","assistant"].includes(row.role) || !row.content || row.payload?.proactive || row.payload?.inbox_cancelled) continue;
    message(row.role, row.content);
  }
  if (!messages.childElementCount) {
    const empty = document.createElement("p");
    empty.className = "empty"; empty.textContent = "What’s on your mind?";
    messages.append(empty);
  }
  if (follow) bottom();
}
async function sync() {
  const version = revision;
  const state = await api("bootstrap");
  if (version !== revision) return;
  cursor = state.replay_after ?? state.cursor ?? 0;
  active = state.active_turn?.turn_id ?? null;
  online = state.host?.online === true;
  history(state.history || []);
  status(!online ? "The home server is offline." : active ? "Bunny Man is thinking…" : "");
  refresh = false;
  controls();
}
function schedule(delay) {
  clearTimeout(timer);
  if (signedIn && !document.hidden) timer = setTimeout(poll, delay);
}
async function poll() {
  if (!signedIn || document.hidden) return;
  if (polling || sending) { schedule(250); return; }
  polling = true;
  let delay;
  try {
    if (refresh || !online) await sync();
    else {
      const version = revision;
      const page = await api("events", {after:cursor});
      if (version !== revision) return;
      let endNotice = "";
      const follow = nearBottom();
      const changed = new Set();
      for (const e of page.events ?? []) {
        if (e.cursor <= cursor) continue;
        cursor = e.cursor;
        const p = e.payload;
        if (p.type === "start") {
          active = e.turn_id; bubble = null; status("Bunny Man is thinking…"); controls();
        } else if (p.type === "delta" || p.type === "replace") {
          bubble ??= { body: message("assistant", ""), text: "" };
          const text = p.text ?? "";
          bubble.text = p.type === "delta" ? bubble.text + text : text;
          changed.add(bubble);
          status("");
        } else if (p.type === "end" || p.type === "history" || p.type === "inbox_opened" || p.type === "work_update") {
          refresh = true;
          if (p.type === "end" && p.status === "failed") endNotice = "Bunny Man couldn’t finish this reply. You can try again.";
          if (p.type === "end" && p.status === "cancelled") endNotice = "Reply stopped.";
        }
      }
      for (const reply of changed) reply.body.innerHTML = formatReply(reply.text);
      if (changed.size && follow) bottom();
      if (refresh) await sync();
      if (endNotice) status(endNotice);
      if (page.has_more) delay = 0;
    }
  } catch (err) {
    if (signedIn) { status(err.message || friendly.unavailable); refresh = true; }
    delay = 3000;
  } finally {
    polling = false;
    schedule(delay ?? (active ? 380 : 10000));
  }
}
function resize() {
  field.style.height = "auto";
  field.style.height = field.scrollHeight + "px";
  controls();
}
field.addEventListener("input", resize);
field.addEventListener("keydown", (e) => {
  if (e.key === "Enter" && !e.shiftKey && !e.isComposing && !send.disabled && !active) {
    e.preventDefault(); $("composer").requestSubmit();
  }
});
$("composer").addEventListener("submit", async (e) => {
  e.preventDefault();
  const text = field.value.trim();
  if (!text || active || sending || !online) return;
  sending = true; revision++; controls();
  if (pending?.text !== text) pending = {text, client_message_id:crypto.randomUUID(), mode:"talk"};
  try {
    const reply = await api("submit", pending);
    active = reply.turn_id;
    const alreadyFinished = ["failed","cancelled","completed"].includes(reply.status);
    pending = null;
    if (field.value.trim() === text) field.value = "";
    message("user", text); bottom(); resize(); bubble = null;
    refresh = alreadyFinished;
    status("Bunny Man is thinking…");
  } catch (err) {
    status(err.message || friendly.unavailable);
    refresh = true;
  } finally {
    sending = false; controls(); schedule(0);
  }
});
stop.addEventListener("click", async () => {
  if (!active) return;
  stop.disabled = true;
  try { await api("cancel", {turn_id:active}); status("Stopping reply…"); }
  catch (err) { status(err.message); }
  finally { stop.disabled = false; schedule(0); }
});
$("logout").addEventListener("click", async () => {
  try {
    const r = await fetch("/logout", {method:"POST"});
    if (!r.ok) throw new Error();
    showWelcome("");
  } catch { status("Sign-out couldn’t complete. Try again."); }
});
document.addEventListener("visibilitychange", () => {
  if (document.hidden) clearTimeout(timer);
  else { refresh = true; schedule(0); }
});
window.addEventListener("online", () => { refresh = true; schedule(0); });
async function start() {
  const loginFailed = new URL(location.href).searchParams.has("login");
  if (loginFailed) window.history.replaceState(null, "", "/");
  try {
    await api("register", {name:"Web browser"});
    signedIn = true;
    welcome.hidden = true;
    chat.hidden = false;
    await poll();
    resize();
  } catch (err) {
    if (loginFailed) $("auth-status").textContent = "Sign-in didn’t finish. Try again with the Google account you use for Bunny Man.";
    else if (!welcome.hidden && !$("auth-status").textContent && err.message === friendly.unavailable) $("auth-status").textContent = "The home server couldn’t be reached. Reload to try again.";
  }
}
start();
