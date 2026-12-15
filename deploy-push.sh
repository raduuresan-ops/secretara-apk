#!/bin/bash
# ====================================================================
#  Planner – functiile de pe server (se ruleaza din Google Cloud Shell; se poate rula din nou oricand)
#
#  1) plannerPush: de cate ori se adauga / modifica / sterge un memento sau o alarma, trimite un semnal
#     (Firebase Cloud Messaging) celorlalte telefoane ale contului, care programeaza singure alarma,
#     chiar daca Planner e inchis.
#  2) plannerApi (v6.1): „usa” prin care un asistent (ex. Muse de la Meta) poate CITI sarcinile si memento-urile
#     si ADAUGA sarcini / memento-uri / alarme, cu o cheie generata in Planner (Setari → 🤖 Asistent AI).
#     Nu poate sterge si nu poate modifica nimic din ce exista. Zilele de nastere nu sunt aratate.
#
#  Cum se ruleaza: console.cloud.google.com → proiectul secretara-58cb2 → butonul „>_” (Activate Cloud Shell),
#  apoi lipesti:   curl -sL https://raw.githubusercontent.com/raduuresan-ops/secretara-apk/main/deploy-push.sh | bash
#  Necesita planul Blaze in Firebase.
# ====================================================================
set -e
PROJECT=secretara-58cb2
echo "=== Planner: pun functiile pe server in proiectul $PROJECT ==="
gcloud config set project "$PROJECT" >/dev/null 2>&1 || true

# serviciile Google de care are nevoie o functie (prima data nu sunt pornite; firebase cere intai Cloud Billing API)
echo "Pornesc serviciile Google necesare (prima data dureaza 1-2 minute)..."
gcloud services enable cloudbilling.googleapis.com cloudfunctions.googleapis.com cloudbuild.googleapis.com \
  artifactregistry.googleapis.com run.googleapis.com eventarc.googleapis.com pubsub.googleapis.com \
  firestore.googleapis.com fcm.googleapis.com --project "$PROJECT" || echo "Atentie: nu am putut porni toate serviciile (merg mai departe)."

# functiile trebuie sa stea in aceeasi zona ca baza de date
LOC=$(gcloud firestore databases describe --database='(default)' --project "$PROJECT" --format='value(locationId)' 2>/dev/null || true)
case "$LOC" in
  eur3) REGION=europe-west1 ;;
  nam5|nam7) REGION=us-central1 ;;
  "") echo "Nu pot afla unde e baza de date. Esti in proiectul secretara-58cb2 si ai Cloud Shell pornit din contul tau?"; exit 1 ;;
  *) REGION="$LOC" ;;
esac
echo "Baza de date: $LOC  →  functiile: $REGION"

DIR="$HOME/planner-push"
rm -rf "$DIR"; mkdir -p "$DIR/functions"; cd "$DIR"
cat > firebase.json <<'EOF'
{ "functions": [ { "source": "functions", "codebase": "default" } ] }
EOF
cat > functions/package.json <<'EOF'
{
  "name": "planner-push",
  "private": true,
  "main": "index.js",
  "engines": { "node": "22" },
  "dependencies": { "firebase-admin": "^13.0.0", "firebase-functions": "^6.1.0" }
}
EOF
echo "PUSH_REGION=$REGION" > functions/.env
cat > functions/index.js <<'EOF'
// Planner – functiile de pe server.
// Datele contului: users/{uid}/items/{cheie~id} = { k, id, j (JSON), del, u, s, dev }; telefoanele: users/{uid}/devices/{dev} = { token }.
// Cheia pentru asistent: users/{uid}/devices/_muse = { on, hash (sha256 al cheii), made, used, calls } (fara token: plannerPush o ignora).
const { onDocumentWritten } = require("firebase-functions/v2/firestore");
const { onRequest } = require("firebase-functions/v2/https");
const admin = require("firebase-admin");
const crypto = require("crypto");
admin.initializeApp();
const REGION = process.env.PUSH_REGION || "europe-west3";

// ---------------------------------------------------------------- 1) semnal instant catre telefoane
exports.plannerPush = onDocumentWritten(
  { document: "users/{uid}/items/{docId}", region: REGION, maxInstances: 5 },
  async (event) => {
    const b = event.data && event.data.before && event.data.before.exists ? event.data.before.data() : null;
    const a = event.data && event.data.after && event.data.after.exists ? event.data.after.data() : null;
    const doc = a || b; if (!doc) return;
    const k = doc.k || String(event.params.docId).split("~")[0];
    if (k !== "reminders") return;                                    // doar memento-urile si alarmele
    if (a && b && a.j === b.j && !!a.del === !!b.del) return;          // s-a schimbat doar ora serverului
    const parse = (d) => { try { return d && d.j ? JSON.parse(d.j) : null; } catch (e) { return null; } };
    const r = a && !a.del ? parse(a) : null, old = parse(b);
    const nid = (r && r.nid != null) ? r.nid : (old && old.nid);
    if (nid == null) return;
    const sender = (a && a.dev) || (b && b.dev) || "";
    const snap = await admin.firestore().collection(`users/${event.params.uid}/devices`).get();
    const targets = snap.docs.filter((d) => d.id !== sender && d.get("token"));
    if (!targets.length) return;
    let j = r ? JSON.stringify(r) : "";
    if (j.length > 3500 && r) { r.text = String(r.text || "").slice(0, 1500); j = JSON.stringify(r); }
    const due = (r && r.due) || (old && old.due) || 0;
    const soon = !r || (due && due - Date.now() < 12 * 3600000) || (r && r.repeat);
    const res = await admin.messaging().sendEachForMulticast({
      tokens: targets.map((d) => d.get("token")),
      data: { k: "reminders", del: r ? "0" : "1", nid: String(nid), j },
      android: { priority: soon ? "high" : "normal", ttl: 2 * 24 * 3600 * 1000 },
    });
    // telefoanele dezinstalate / deconectate: le scoatem din lista
    res.responses.forEach((x, i) => {
      const c = (x.error && x.error.code) || "";
      if (!x.success && /registration-token-not-registered|invalid-registration-token/.test(c)) targets[i].ref.delete().catch(() => {});
    });
    console.log(`memento ${nid}: ${r ? "schimbat" : "sters"} → ${res.successCount}/${targets.length} telefoane`);
  }
);

// ---------------------------------------------------------------- 2) API pentru asistent (citire + adaugare)
const TZ = "Europe/Bucharest";
const pad = (n) => String(n).padStart(2, "0");
const FMT = new Intl.DateTimeFormat("en-US", { timeZone: TZ, hourCycle: "h23", year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", second: "2-digit" });
function tzOff(ms) { // cat e ora Romaniei inaintea UTC, in ms
  const t = Math.floor(ms / 1000) * 1000, p = FMT.formatToParts(new Date(t)), g = (x) => +p.find((y) => y.type === x).value;
  return Date.UTC(g("year"), g("month") - 1, g("day"), g("hour") % 24, g("minute"), g("second")) - t;
}
function localMs(y, mo, d, h, mi) { // ora din Romania → ms
  const guess = Date.UTC(y, mo - 1, d, h, mi), o1 = tzOff(guess);
  let t = guess - o1; const o2 = tzOff(t); if (o2 !== o1) t = guess - o2;
  return t;
}
function parts(ms) { const off = tzOff(ms), d = new Date(ms + off); return { y: d.getUTCFullYear(), mo: d.getUTCMonth() + 1, d: d.getUTCDate(), h: d.getUTCHours(), mi: d.getUTCMinutes(), off }; }
const fmtLocal = (ms) => { const p = parts(ms); return `${p.y}-${pad(p.mo)}-${pad(p.d)} ${pad(p.h)}:${pad(p.mi)}`; };
const isoLocal = (ms) => { const p = parts(ms), o = Math.round(p.off / 60000), s = o >= 0 ? "+" : "-";
  return `${p.y}-${pad(p.mo)}-${pad(p.d)}T${pad(p.h)}:${pad(p.mi)}:00${s}${pad(Math.floor(Math.abs(o) / 60))}:${pad(Math.abs(o) % 60)}`; };
const roDate = (ms) => new Date(ms).toLocaleDateString("ro-RO", { timeZone: TZ });   // ca in aplicatie (sarcini)
// „2026-12-15T10:00”, „2026-12-15 10:00”, „2026-12-15” (ora 10:00) sau cu fus orar („…Z”, „…+02:00”)
function parseWhen(s, defH = 10) {
  const m = /^(\d{4})-(\d{1,2})-(\d{1,2})(?:[T ](\d{1,2}):(\d{2})(?::\d{2}(?:\.\d+)?)?)?\s*(Z|[+-]\d{2}:?\d{2})?$/i.exec(String(s || "").trim());
  if (!m) return null;
  const [y, mo, d, h, mi] = [+m[1], +m[2], +m[3], m[4] != null ? +m[4] : defH, m[5] != null ? +m[5] : 0];
  if (mo < 1 || mo > 12 || d < 1 || d > 31 || h > 23 || mi > 59) return null;
  if (m[6]) {
    const tz = m[6].toUpperCase() === "Z" ? "Z" : m[6].replace(/^([+-]\d{2})(\d{2})$/, "$1:$2");
    const t = Date.parse(`${m[1]}-${pad(mo)}-${pad(d)}T${pad(h)}:${pad(mi)}:00${tz}`);
    return isNaN(t) ? null : { ms: t, hasTime: m[4] != null };
  }
  return { ms: localMs(y, mo, d, h, mi), hasTime: m[4] != null };
}
function addPeriod(ms, rep) { const p = parts(ms);
  if (rep === "daily") return localMs(p.y, p.mo, p.d + 1, p.h, p.mi);
  if (rep === "weekly") return localMs(p.y, p.mo, p.d + 7, p.h, p.mi);
  if (rep === "monthly") return localMs(p.y, p.mo + 1, p.d, p.h, p.mi);
  if (rep === "yearly") return localMs(p.y + 1, p.mo, p.d, p.h, p.mi);
  return Infinity;
}
function nextAt(r, from) { // urmatoarea data la care suna (pentru cele care se repeta)
  let t = r.due; if (!r.repeat || t >= from) return t;
  for (let i = 0; i < 4000 && t < from; i++) t = addPeriod(t, r.repeat);
  return t;
}
const norm = (s) => String(s || "").normalize("NFD").replace(/[̀-ͯ]/g, "").toLowerCase();
const words = (s) => norm(s).split(/[^a-z0-9]+/).filter(Boolean);
const REP = { daily: "daily", zilnic: "daily", weekly: "weekly", saptamanal: "weekly", monthly: "monthly", lunar: "monthly", yearly: "yearly", anual: "yearly", none: null, "": null };
const newId = () => Date.now() * 10 + crypto.randomInt(10);

async function checkKey(req) {
  const raw = String(req.get("x-api-key") || req.get("authorization") || "").replace(/^Bearer\s+/i, "").trim();
  const m = /^([A-Za-z0-9]{10,64})\.([A-Za-z0-9_-]{30,})$/.exec(raw);
  if (!m) return null;
  const ref = admin.firestore().doc(`users/${m[1]}/devices/_muse`), d = await ref.get();
  if (!d.exists || !d.get("on")) return null;
  const a = Buffer.from(crypto.createHash("sha256").update(raw).digest("hex")), b = Buffer.from(String(d.get("hash") || ""));
  if (a.length !== b.length || !crypto.timingSafeEqual(a, b)) return null;
  ref.update({ used: Date.now(), calls: admin.firestore.FieldValue.increment(1) }).catch(() => {});
  return { uid: m[1] };
}
async function loadAll(uid, kinds) {
  const snap = await admin.firestore().collection(`users/${uid}/items`).where("k", "in", kinds).get();
  const out = {}; kinds.forEach((k) => (out[k] = []));
  snap.forEach((d) => { const x = d.data(); if (x.del || !x.j) return; try { out[x.k].push(JSON.parse(x.j)); } catch (e) {} });
  return out;
}
const folderName = (folders, id) => { const f = folders.find((x) => x.id === id); return f ? f.name : null; };
async function writeItem(uid, k, item) {
  await admin.firestore().doc(`users/${uid}/items/${k}~${item.id}`).set({
    k, id: item.id, j: JSON.stringify(item), u: Date.now(), s: admin.firestore.FieldValue.serverTimestamp(), dev: "muse" });
}
async function folderFor(uid, folders, name, kind) { // folderul cu acest nume; daca nu exista, il face
  if (!name) return null;
  const n = norm(name).trim(); if (!n) return null;
  const f = folders.find((x) => norm(x.name).trim() === n);
  if (f) {
    const kinds = f.kinds || ["tasks", "mem"];
    if (!kinds.includes(kind)) { f.kinds = kinds.concat(kind); await writeItem(uid, "folders", f); }
    return f.id;
  }
  const nf = { id: newId(), name: String(name).trim().slice(0, 60).replace(/^./, (c) => c.toUpperCase()), keys: "", kinds: [kind] };
  await writeItem(uid, "folders", nf);
  return nf.id;
}

function showReminder(r, folders, from) {
  const at = nextAt(r, from);
  return { id: String(r.id), kind: "reminder", type: r.type === "alarm" ? "alarm" : "memento", text: r.text,
    when: fmtLocal(at), when_iso: isoLocal(at), repeat: r.repeat || "none", folder: folderName(folders, r.cat),
    done: !!r.done, rang: !!r.fired, added_by_assistant: r.src === "muse" };
}
function showTask(t, folders) {
  const o = { id: String(t.id), kind: t.list ? "list" : "task", text: t.text, due: t.due || null, priority: t.priority || null,
    folder: folderName(folders, t.cat), created: t.day || null, added_by_assistant: t.src === "muse" };
  if (t.list) o.items = t.list.map((x) => ({ text: x.t, done: !!x.d }));
  return o;
}

function apiDoc(base) {
  return {
    openapi: "3.0.3",
    info: { title: "Planner API", version: "1.0",
      description: "Personal planner (Romanian). Read tasks, lists, mementos and alarms; add new tasks, mementos and alarms. " +
        "Cannot delete or change existing items. All times are Romania local time (Europe/Bucharest). " +
        "A new alarm/memento is delivered to the user's phones within seconds and rings there. Texts are usually in Romanian." },
    servers: [{ url: base }],
    components: { securitySchemes: { apiKey: { type: "apiKey", in: "header", name: "X-API-Key" } } },
    security: [{ apiKey: [] }],
    paths: {
      "/items": { get: { operationId: "listItems", summary: "List tasks/lists and mementos/alarms",
        parameters: [
          { name: "kind", in: "query", schema: { type: "string", enum: ["all", "reminders", "tasks"], default: "all" } },
          { name: "from", in: "query", description: "Mementos/alarms from this date (YYYY-MM-DD). Default: upcoming from today; past ones: no limit.", schema: { type: "string" } },
          { name: "to", in: "query", description: "Mementos/alarms up to this date inclusive (YYYY-MM-DD). Default: no limit.", schema: { type: "string" } },
          { name: "past", in: "query", description: "Past mementos/alarms (already rang; from history, newest first, in 'past_reminders'): yes = include (default), no = only upcoming, only = only past.", schema: { type: "string", enum: ["yes", "no", "only"], default: "yes" } },
          { name: "q", in: "query", description: "Only items containing all these words (accents ignored).", schema: { type: "string" } },
          { name: "folder", in: "query", description: "Only items in this folder (name).", schema: { type: "string" } },
          { name: "limit", in: "query", schema: { type: "integer", default: 100, maximum: 500 } }],
        responses: { 200: { description: "{ now, reminders: [upcoming, soonest first], past_reminders: [already rang, newest first, status done|rang_not_marked_done], tasks: [...] }" } } } },
      "/folders": { get: { operationId: "listFolders", summary: "Folder names", responses: { 200: { description: "{ folders: [{ name, used_for }] }" } } } },
      "/reminders": { post: { operationId: "addReminder", summary: "Add a memento (notification) or an alarm (rings)",
        requestBody: { required: true, content: { "application/json": { schema: { type: "object", required: ["text", "when"], properties: {
          text: { type: "string", description: "What to remind, e.g. 'Programare la dentist'" },
          when: { type: "string", description: "Romania local time 'YYYY-MM-DDTHH:MM' (or 'YYYY-MM-DD' = 10:00). Must be in the future." },
          type: { type: "string", enum: ["memento", "alarm"], default: "memento" },
          repeat: { type: "string", enum: ["none", "daily", "weekly", "monthly", "yearly"], default: "none" },
          folder: { type: "string", description: "Optional folder name (created if missing)" },
          force: { type: "boolean", description: "Add even if an identical one exists the same day" } } } } } },
        responses: { 201: { description: "Added" }, 409: { description: "Identical memento already exists; resend with force=true to add anyway" } } } },
      "/tasks": { post: { operationId: "addTask", summary: "Add a task (to-do, no ringing)",
        requestBody: { required: true, content: { "application/json": { schema: { type: "object", required: ["text"], properties: {
          text: { type: "string" },
          due: { type: "string", description: "Optional due date YYYY-MM-DD" },
          priority: { type: "string", enum: ["none", "important", "urgent"], default: "none" },
          folder: { type: "string", description: "Optional folder name (created if missing)" } } } } } },
        responses: { 201: { description: "Added" } } } },
    },
  };
}
function helpText(base) {
  return [
    "Planner API (citire + adaugare) – pentru asistenti AI (ex. Muse de la Meta)",
    "",
    `Adresa: ${base}`,
    `Descriere OpenAPI: ${base}/openapi.json`,
    "Autentificare: header  X-API-Key: <cheia>   (sau Authorization: Bearer <cheia>). Cheia se genereaza in aplicatia Planner:",
    "  Setari → 🤖 Asistent AI (Muse) → Genereaza cheie. Se poate dezactiva oricand de acolo.",
    "Toate orele sunt ora Romaniei (Europe/Bucharest). Textele sunt de obicei in romana.",
    "",
    "GET  /items?kind=all|reminders|tasks&from=YYYY-MM-DD&to=YYYY-MM-DD&past=yes|no|only&q=cuvinte&folder=Nume&limit=100",
    "     sarcinile/listele, memento-urile/alarmele viitoare (reminders, de azi incolo) si cele trecute",
    "     (past_reminders, din istoric, cele mai noi primele; status done = bifat Gata, rang_not_marked_done = a sunat)",
    "GET  /folders",
    "POST /reminders  {\"text\":\"Programare dentist\",\"when\":\"2026-12-15T10:00\",\"type\":\"memento|alarm\",\"repeat\":\"none|daily|weekly|monthly|yearly\",\"folder\":\"Optional\"}",
    "     alarma / memento-ul ajunge in cateva secunde pe telefoanele utilizatorului si suna acolo",
    "     409 = exista deja unul identic in aceeasi zi; trimite din nou cu \"force\":true ca sa-l adaugi totusi",
    "POST /tasks      {\"text\":\"Cumpar becuri\",\"due\":\"2026-12-16\",\"priority\":\"none|important|urgent\",\"folder\":\"Optional\"}",
    "",
    "Nu se poate sterge sau modifica nimic. Zilele de nastere si anunturile automate nu sunt aratate.",
  ].join("\n");
}

exports.plannerApi = onRequest({ region: REGION, invoker: "public", maxInstances: 3, timeoutSeconds: 30, memory: "256MiB" }, async (req, res) => {
  const host = req.get("host") || "";
  const base = /cloudfunctions\.net$/.test(host) ? `https://${host}/plannerApi` : `https://${host}`;
  const path = (req.path || "/").replace(/\/+$/, "") || "/";
  const err = (code, msg) => res.status(code).json({ error: msg });
  try {
    if (req.method === "GET" && (path === "/" || path === "/docs")) return res.type("text/plain; charset=utf-8").send(helpText(base));
    if (req.method === "GET" && path === "/openapi.json") return res.json(apiDoc(base));
    if (req.method === "GET" && path === "/health") return res.json({ ok: true, now: isoLocal(Date.now()) });

    const who = await checkKey(req);
    if (!who) return err(401, "Missing or wrong API key (header X-API-Key). Generate it in Planner: Setari → Asistent AI.");
    const uid = who.uid, now = Date.now();

    if (req.method === "GET" && path === "/folders") {
      const { folders } = await loadAll(uid, ["folders"]);
      return res.json({ folders: folders.map((f) => ({ name: f.name, used_for: (f.kinds || ["tasks", "mem"]).map((k) => (k === "mem" ? "reminders" : k)) })) });
    }

    if (req.method === "GET" && path === "/items") {
      const kind = ["reminders", "tasks"].includes(req.query.kind) ? req.query.kind : "all";
      const fp = req.query.from ? parseWhen(req.query.from, 0) : null, tp = req.query.to ? parseWhen(req.query.to, 0) : null;
      if ((req.query.from && !fp) || (req.query.to && !tp)) return err(400, "from/to must be YYYY-MM-DD");
      const today = parts(now), from = fp ? fp.ms : localMs(today.y, today.mo, today.d, 0, 0);
      const to = tp ? (tp.hasTime ? tp.ms : addPeriod(tp.ms, "daily") - 1) : Infinity;
      const q = words(req.query.q), lim = Math.min(Math.max(parseInt(req.query.limit, 10) || 100, 1), 500);
      // v6.2: si cele trecute (istoricul memento-urilor/alarmelor): past=yes (implicit) | no | only
      const past = req.query.past === "no" ? "no" : req.query.past === "only" ? "only" : "yes";
      const all = await loadAll(uid, ["reminders", "tasks", "folders"].concat(kind !== "tasks" && past !== "no" ? ["remHistory"] : [])), folders = all.folders;
      const fId = req.query.folder ? (folders.find((f) => norm(f.name).trim() === norm(req.query.folder).trim()) || { id: "-" }).id : null;
      const okText = (t, extra) => { const w = words(t + " " + (extra || "")); return q.every((x) => w.some((y) => y.startsWith(x))); };
      const out = { now: fmtLocal(now), timezone: TZ };
      if (kind !== "tasks" && past !== "no") {
        // trecutele: din istoric, cele mai noi primele; fara anunturile automate „⏳ Mai sunt N zile”
        const pFrom = fp ? fp.ms : -Infinity, pTo = Math.min(to, now);
        out.past_reminders = (all.remHistory || [])
          .filter((h) => h.status === "done" || h.status === "expired")
          .filter((h) => !/^\s*⏳/.test(h.text || "") && h.due >= pFrom && h.due <= pTo && (fId == null || h.cat === fId) && okText(h.text))
          .sort((a, b) => b.due - a.due).slice(0, lim)
          .map((h) => ({ id: String(h.id), kind: "past_reminder", type: h.type === "alarm" ? "alarm" : "memento", text: h.text,
            when: fmtLocal(h.due), when_iso: isoLocal(h.due), repeat: h.repeat || "none", folder: folderName(folders, h.cat),
            status: h.status === "done" ? "done" : "rang_not_marked_done" }));
      }
      if (kind !== "tasks" && past !== "only") {
        out.reminders = all.reminders
          .filter((r) => !r.bday && !r.series && !r.kwOf && !r.done && (fId == null || r.cat === fId) && okText(r.text))
          .map((r) => [nextAt(r, from), r]).filter(([t]) => t >= from && t <= to)
          .sort((a, b) => a[0] - b[0]).slice(0, lim).map(([, r]) => showReminder(r, folders, from));
      }
      if (kind !== "reminders" && past !== "only") {
        out.tasks = all.tasks.filter((t) => !t.done && (fId == null || t.cat === fId) && okText(t.text, (t.list || []).map((x) => x.t).join(" ")))
          .slice(0, lim).map((t) => showTask(t, folders));
      }
      return res.json(out);
    }

    if (req.method === "POST" && path === "/reminders") {
      const b = req.body || {};
      const text = String(b.text || "").replace(/\s+/g, " ").trim().slice(0, 500);
      if (!text) return err(400, "text is required");
      const w = parseWhen(b.when);
      if (!w) return err(400, "when must be Romania local time 'YYYY-MM-DDTHH:MM' (or 'YYYY-MM-DD' for 10:00)");
      const repKey = norm(b.repeat || "none").trim();
      if (!(repKey in REP)) return err(400, "repeat must be none, daily, weekly, monthly or yearly");
      const repeat = REP[repKey];
      let due = w.ms;
      if (due > now + 5 * 366 * 86400000) return err(400, "when is too far in the future");
      if (due < now + 30000) {
        if (!repeat) return err(400, `when is in the past (now it is ${fmtLocal(now)} in Romania)`);
        due = nextAt({ due, repeat }, now + 30000);
      }
      const type = /^alarm|^alarma/.test(norm(b.type)) ? "alarm" : "popup";
      const all = await loadAll(uid, ["reminders", "folders"]);
      if (!b.force) {
        const same = all.reminders.find((r) => !r.done && norm(r.text).trim() === norm(text) && Math.abs(nextAt(r, now) - due) < 86400000);
        if (same) return res.status(409).json({ error: "An identical memento already exists that day. Send again with force=true to add it anyway.", existing: showReminder(same, all.folders, now) });
      }
      const cat = await folderFor(uid, all.folders, b.folder, "mem");
      const id = newId();
      const r = { id, nid: (id % 1000000000) * 2, text, due, type, repeat, fired: false, done: false, cat, src: "muse" };
      await writeItem(uid, "reminders", r);
      console.log(`api: ${type} adaugat de asistent (${uid.slice(0, 6)}…)`);
      return res.status(201).json({ added: showReminder(r, all.folders.concat(cat && !folderName(all.folders, cat) ? [{ id: cat, name: b.folder }] : []), now),
        note: "It reaches the user's phones within seconds." });
    }

    if (req.method === "POST" && path === "/tasks") {
      const b = req.body || {};
      const text = String(b.text || "").replace(/\s+/g, " ").trim().slice(0, 500);
      if (!text) return err(400, "text is required");
      let due = "";
      if (b.due) { const w = parseWhen(b.due, 12); if (!w) return err(400, "due must be YYYY-MM-DD"); due = roDate(w.ms); }
      const pr = norm(b.priority); const priority = /urgent/.test(pr) ? "urgent" : /important/.test(pr) ? "important" : "";
      const { folders } = await loadAll(uid, ["folders"]);
      const cat = await folderFor(uid, folders, b.folder, "tasks");
      const d = new Date(now);
      const t = { id: newId(), text, date: d.toLocaleString("ro-RO", { timeZone: TZ }), day: roDate(now), time: d.toLocaleTimeString("ro-RO", { timeZone: TZ }),
        done: false, priority, due, action: "created", cat, src: "muse" };
      await writeItem(uid, "tasks", t);
      return res.status(201).json({ added: showTask(t, folders.concat(cat && !folderName(folders, cat) ? [{ id: cat, name: b.folder }] : [])) });
    }

    return err(404, "Unknown address. See " + base + " for the list.");
  } catch (e) {
    console.error("api:", e);
    return err(500, "Server error: " + (e && e.message || e));
  }
});
EOF

echo "Instalez bibliotecile (1-2 minute)..."
(cd functions && npm install --no-audit --no-fund --silent)
FB="npx -y firebase-tools@14"
if ! $FB projects:list >/dev/null 2>&1; then
  echo ""
  echo ">>> Conectarea la Firebase: deschide linkul de mai jos, alege contul tau Google, copiaza codul si lipeste-l aici."
  $FB login --no-localhost
fi
echo "Pun functiile pe server (prima data poate dura 3-5 minute)..."
if ! $FB deploy --only functions --project "$PROJECT" --non-interactive --force; then
  echo "Prima incercare n-a mers (la prima pornire, Google mai pregateste permisiunile). Mai incerc o data peste 90 de secunde..."
  sleep 90
  $FB deploy --only functions --project "$PROJECT" --non-interactive --force
fi
URL="https://$REGION-$PROJECT.cloudfunctions.net/plannerApi"
echo ""
echo "Verific adresa pentru asistent..."
if curl -fsS "$URL/health" >/dev/null 2>&1; then echo "Adresa raspunde: $URL"; else echo "Atentie: $URL nu raspunde inca (mai incearca peste un minut in browser)."; fi
echo ""
echo "=== GATA: plannerPush si plannerApi sunt pornite in $REGION. Poti inchide Cloud Shell. ==="
echo "    Adresa pentru Muse: $URL"
