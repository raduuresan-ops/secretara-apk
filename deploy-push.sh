#!/bin/bash
# ====================================================================
#  Planner – porneste SINCRONIZAREA INSTANT (se ruleaza O SINGURA DATA, din Google Cloud Shell)
#
#  Pune pe serverul Firebase o functie mica: de cate ori se adauga / modifica / sterge un memento sau o alarma,
#  trimite un semnal (Firebase Cloud Messaging) celorlalte telefoane ale contului, care programeaza singure
#  alarma, chiar daca Planner e inchis.
#
#  Cum se ruleaza: console.cloud.google.com → proiectul secretara-58cb2 → butonul „>_” (Activate Cloud Shell),
#  apoi lipesti:   curl -sL https://raw.githubusercontent.com/raduuresan-ops/secretara-apk/main/deploy-push.sh | bash
#  Necesita planul Blaze in Firebase. Se poate rula din nou oricand (inlocuieste functia).
# ====================================================================
set -e
PROJECT=secretara-58cb2
echo "=== Planner: pornesc sincronizarea instant in proiectul $PROJECT ==="
gcloud config set project "$PROJECT" >/dev/null 2>&1 || true

# serviciile Google de care are nevoie o functie (prima data nu sunt pornite; firebase cere intai Cloud Billing API)
echo "Pornesc serviciile Google necesare (prima data dureaza 1-2 minute)..."
gcloud services enable cloudbilling.googleapis.com cloudfunctions.googleapis.com cloudbuild.googleapis.com \
  artifactregistry.googleapis.com run.googleapis.com eventarc.googleapis.com pubsub.googleapis.com \
  firestore.googleapis.com fcm.googleapis.com --project "$PROJECT" || echo "Atentie: nu am putut porni toate serviciile (merg mai departe)."

# functia trebuie sa stea in aceeasi zona ca baza de date
LOC=$(gcloud firestore databases describe --database='(default)' --project "$PROJECT" --format='value(locationId)' 2>/dev/null || true)
case "$LOC" in
  eur3) REGION=europe-west1 ;;
  nam5|nam7) REGION=us-central1 ;;
  "") echo "Nu pot afla unde e baza de date. Esti in proiectul secretara-58cb2 si ai Cloud Shell pornit din contul tau?"; exit 1 ;;
  *) REGION="$LOC" ;;
esac
echo "Baza de date: $LOC  →  functia: $REGION"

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
// Planner: semnal instant catre celelalte telefoane cand se schimba un memento / o alarma.
// Datele contului: users/{uid}/items/{cheie~id} = { k, id, j (JSON), del, dev }; telefoanele: users/{uid}/devices/{dev} = { token }.
const { onDocumentWritten } = require("firebase-functions/v2/firestore");
const admin = require("firebase-admin");
admin.initializeApp();

exports.plannerPush = onDocumentWritten(
  { document: "users/{uid}/items/{docId}", region: process.env.PUSH_REGION || "europe-west3", maxInstances: 5 },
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
EOF

echo "Instalez bibliotecile (1-2 minute)..."
(cd functions && npm install --no-audit --no-fund --silent)
FB="npx -y firebase-tools@14"
if ! $FB projects:list >/dev/null 2>&1; then
  echo ""
  echo ">>> Conectarea la Firebase: deschide linkul de mai jos, alege contul tau Google, copiaza codul si lipeste-l aici."
  $FB login --no-localhost
fi
echo "Pun functia pe server (prima data poate dura 3-5 minute)..."
if ! $FB deploy --only functions --project "$PROJECT" --non-interactive --force; then
  echo "Prima incercare n-a mers (la prima pornire, Google mai pregateste permisiunile). Mai incerc o data peste 90 de secunde..."
  sleep 90
  $FB deploy --only functions --project "$PROJECT" --non-interactive --force
fi
echo ""
echo "=== GATA: functia plannerPush e pornita in $REGION. Poti inchide Cloud Shell. ==="
