// Lecture d'une photo de feuille de match (FFG) : renvoie les notes lues, ligne par ligne.
// Secrets à définir dans Supabase (Edge Functions › Secrets) : ANTHROPIC_API_KEY, et en option ANTHROPIC_MODEL.
import { createClient } from "npm:@supabase/supabase-js@2";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });

const PROMPT = `Tu lis la photo d'une feuille de notes de compétition de gymnastique (Fédération française de gymnastique). La photo peut être tournée de 90° : lis-la dans le bon sens.
Le tableau a une ligne par gymnaste (nom en majuscules, prénom, catégorie, club) et des colonnes manuscrites, par exemple :
« Diff. » (difficulté), « Bonif. » (bonifications), « BON. ART. » (artistique, une case par juge J1, J2…), « NOTE E » (pénalités d'exécution, une case par juge J1, J2, J3, J4…), « Pén. » (autres pénalités), « Total ».
Les nombres sont écrits à la main avec une virgule décimale (ex. 6,8). Un trait, une barre « / », une case vide ou une croix « X » veut dire : pas de valeur.
Réponds UNIQUEMENT avec un objet JSON, sans texte autour, de la forme :
{"agres":"saut|barres|poutre|sol|arcons|anneaux|parallele|fixe|inconnu","titre":"texte du titre","nb_juges":<nombre de colonnes de juges NOTE E réellement remplies>,
 "lignes":[{"nom":"NOM","prenom":"Prénom","categorie":"…","club":"…","d":<nombre|null>,"bonif":<nombre|null>,"art":[<nombres>],"e":[<nombres, un par juge J1, J2… dans l'ordre>],"pen":<nombre|null>,"total":<nombre|null>,"doute":"<ce qui est difficile à lire, sinon vide>"}]}
Utilise le point comme séparateur décimal dans le JSON. N'invente aucune valeur : si un chiffre est illisible, mets null et explique dans « doute ».`;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "methode" }, 405);
  try {
    const auth = req.headers.get("Authorization") || "";
    const { competition_id, image, media_type } = await req.json();
    if (!competition_id || !image) return json({ error: "parametres" }, 400);
    if (String(image).length > 7_000_000) return json({ error: "image_trop_lourde" }, 413);
    // seuls les membres du club de la compétition peuvent lancer une lecture (contrôlé par les règles RLS)
    const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: auth } } });
    const { data: comp, error: ce } = await sb.from("competitions").select("id").eq("id", competition_id).maybeSingle();
    if (ce || !comp) return json({ error: "acces" }, 403);
    const key = Deno.env.get("ANTHROPIC_API_KEY");
    if (!key) return json({ error: "cle_absente" }, 503);
    const r = await fetch("https://api.anthropic.com/v1/messages", {
      method: "POST",
      headers: { "x-api-key": key, "anthropic-version": "2023-06-01", "content-type": "application/json" },
      body: JSON.stringify({
        model: Deno.env.get("ANTHROPIC_MODEL") || "claude-sonnet-5-5",
        max_tokens: 4000,
        messages: [{ role: "user", content: [
          { type: "image", source: { type: "base64", media_type: media_type || "image/jpeg", data: image } },
          { type: "text", text: PROMPT },
        ] }],
      }),
    });
    const out = await r.json();
    if (!r.ok) return json({ error: "api", detail: out?.error?.message || r.status }, 502);
    const txt = (out.content || []).filter((c: { type: string }) => c.type === "text").map((c: { text: string }) => c.text).join("");
    const m = txt.match(/\{[\s\S]*\}/);
    if (!m) return json({ error: "illisible" }, 422);
    return json(JSON.parse(m[0]));
  } catch (e) {
    return json({ error: "interne", detail: String(e?.message || e) }, 500);
  }
});
