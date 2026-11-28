// Quizzilla — küsimuste automaatne genereerimine (film või mis tahes teema) tehisintellektiga.
// Vercel serverless funktsioon. Võti EI ole koodis — lisa Vercelis
// (Project → Settings → Environment Variables) üks neist:
//   OPENAI_API_KEY   (kasutab vaikimisi mudelit gpt-4o-mini)
//   XAI_API_KEY      (xAI, vaikimisi mudel grok-3-mini)
// Valikuline: QUIZZILLA_AI_MODEL — kirjutab mudeli nime üle.
// Kuritarvituse vältimiseks peab päringus olema kehtiv mängukood + juhi PIN.

const SUPABASE_URL = "https://thrsacygpqwbnkcppmpk.supabase.co";
const SUPABASE_KEY = "sb_publishable_-QaY7mGpitakhestu3w1fg_sCGquRvx"; // avalik võti, sama mis HTML-is

function provider() {
  if (process.env.OPENAI_API_KEY) return { url: "https://api.openai.com/v1/chat/completions", key: process.env.OPENAI_API_KEY, model: process.env.QUIZZILLA_AI_MODEL || "gpt-4o-mini" };
  if (process.env.XAI_API_KEY) return { url: "https://api.x.ai/v1/chat/completions", key: process.env.XAI_API_KEY, model: process.env.QUIZZILLA_AI_MODEL || "grok-3-mini" };
  return null;
}

module.exports = async (req, res) => {
  res.setHeader("Cache-Control", "no-store");
  if (req.method !== "POST") return res.status(405).json({ ok: false, error: "POST only" });
  const p = provider();
  if (!p) return res.status(501).json({ ok: false, error: "Tehisintellekti võti puudub (OPENAI_API_KEY või XAI_API_KEY Verceli seadetes). Kirjuta küsimused praegu ise." });

  let body = req.body;
  if (typeof body === "string") { try { body = JSON.parse(body); } catch { body = {}; } }
  const { code, pin, title } = body || {};
  const kind = body && body.kind === "teema" ? "teema" : "film";
  const count = Math.min(15, Math.max(1, parseInt(body && body.count, 10) || 12));
  const movie = String(title || "").trim().slice(0, 120);
  if (!/^\d{6}$/.test(String(code || "")) || !/^\d{4}$/.test(String(pin || ""))) return res.status(400).json({ ok: false, error: "Vigane kood või PIN" });
  if (!movie) return res.status(400).json({ ok: false, error: "Sisesta filmi nimi või teema" });

  // Juhi PIN-i kontroll Supabase'is
  try {
    const r = await fetch(`${SUPABASE_URL}/rest/v1/rpc/kv_host_get`, {
      method: "POST",
      headers: { apikey: SUPABASE_KEY, Authorization: `Bearer ${SUPABASE_KEY}`, "Content-Type": "application/json" },
      body: JSON.stringify({ p_code: String(code), p_pin: String(pin) }),
    });
    const j = await r.json();
    if (!j || !j.ok) return res.status(403).json({ ok: false, error: (j && j.error) || "Vale juhi PIN" });
  } catch (e) {
    return res.status(502).json({ ok: false, error: "Supabase ei vasta" });
  }

  const avoid = Array.isArray(body && body.avoid) ? body.avoid.slice(0, 40).map(x => String(x).slice(0, 200)) : [];
  const avoidTxt = avoid.length ? `\nÄRA korda neid juba olemasolevaid küsimusi:\n- ${avoid.join("\n- ")}` : "";
  const prompt = (kind === "film"
    ? `Koosta ${count} valikvastustega viktoriiniküsimust filmi "${movie}" kohta, mida sõbrad mängivad kohe pärast filmi vaatamist.
Sega: süžee, tegelased, tsitaadid ("Kes ütles…"), detailid, lõpp. Raskus: keskmine, lõbus.
Kirjuta küsimused ja vastused EESTI KEELES (tsitaadid võib jätta originaalkeelde). Igal küsimusel täpselt 4 lühikest vastust (kuni 60 märki), üks õige.
Kui sa seda filmi ei tunne kindlalt, tagasta {"error":"tundmatu"}.
Vasta AINULT JSON-iga kujul: {"questions":[{"text":"...","answers":["a","b","c","d"],"correct":0}]}`
    : `Koosta ${count} valikvastustega viktoriiniküsimust teemal "${movie}" sõprade peoõhtuks.
Kui teema on mingi aasta (nt "Aasta 2026"), küsi selle aasta sündmuste, spordi, kultuuri, tehnoloogia ja meelelahutuse kohta.
Küsimused peavad olema faktiliselt täpsed ja mitmekesised; raskus segamini (kerge kuni raske), lõbus toon.
Kirjuta küsimused ja vastused EESTI KEELES. Igal küsimusel täpselt 4 lühikest vastust (kuni 60 märki), üks õige.
Kui teema on arusaamatu, tagasta {"error":"tundmatu"}.
Vasta AINULT JSON-iga kujul: {"questions":[{"text":"...","answers":["a","b","c","d"],"correct":0}]}`) + avoidTxt;

  try {
    const r = await fetch(p.url, {
      method: "POST",
      headers: { Authorization: `Bearer ${p.key}`, "Content-Type": "application/json" },
      body: JSON.stringify({
        model: p.model,
        temperature: 0.7,
        response_format: { type: "json_object" },
        messages: [
          { role: "system", content: "Sa oled viktoriiniküsimuste koostaja. Vastad ainult kehtiva JSON-iga." },
          { role: "user", content: prompt },
        ],
      }),
    });
    if (!r.ok) {
      const t = await r.text();
      return res.status(502).json({ ok: false, error: `AI teenuse viga (${r.status})`, detail: t.slice(0, 300) });
    }
    const j = await r.json();
    let txt = (j.choices && j.choices[0] && j.choices[0].message && j.choices[0].message.content) || "";
    txt = txt.replace(/^```(json)?/i, "").replace(/```\s*$/, "").trim();
    const data = JSON.parse(txt);
    if (data.error) return res.status(422).json({ ok: false, error: kind === "film" ? "AI ei tunne seda filmi — proovi täpsemat nime (nt koos aastaga)" : "AI ei saanud teemast aru — proovi täpsemalt" });
    const qs = (data.questions || [])
      .filter(q => q && q.text && Array.isArray(q.answers) && q.answers.length >= 2)
      .slice(0, 15)
      .map(q => {
        const answers = q.answers.slice(0, 4).map(a => String(a).slice(0, 120));
        let correct = parseInt(q.correct, 10);
        if (!(correct >= 0 && correct < answers.length)) correct = 0;
        // sega vastuste järjekord, et õige poleks alati esimene
        const order = answers.map((_, i) => i).sort(() => Math.random() - 0.5);
        return { qtype: "valik", text: String(q.text).slice(0, 300), image_url: "", answers: order.map(i => answers[i]), correct: order.indexOf(correct), time_limit: 20 };
      });
    if (!qs.length) return res.status(502).json({ ok: false, error: "AI vastus oli tühi — proovi uuesti" });
    return res.status(200).json({ ok: true, questions: qs, model: p.model });
  } catch (e) {
    return res.status(502).json({ ok: false, error: "AI vastust ei õnnestunud lugeda — proovi uuesti" });
  }
};
