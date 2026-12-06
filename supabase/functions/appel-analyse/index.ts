// =====================================================================
//  Analyse d'un appel du challenge : transcription + bilan par Claude
//
//  1. L'enregistrement (bucket privé « appels ») est transcrit par un
//     service compatible OpenAI (/audio/transcriptions : Groq ou OpenAI).
//  2. La transcription part à Claude (Haiku par défaut) avec les consignes
//     rangées dans webi_ia : aucune consigne n'est écrite ici (dépôt public).
//  3. Le bilan (note, points forts, points faibles, objections…) est rangé
//     dans webi_appels.bilan ; le CRM l'affiche dans l'onglet Appels.
//
//  Appelée par onoff-webhook (clé de service) dès que l'audio est copié,
//  ou par un administrateur depuis le CRM (« Relancer l'analyse »).
//  Corps : { "id": "<id de webi_appels>", "refaire": false }
//
//  Secrets (Supabase → Edge Functions → Secrets) :
//    ANTHROPIC_API_KEY      la clé de l'API Claude
//    TRANSCRIPTION_CLE      la clé du service de transcription
//    TRANSCRIPTION_URL      (facultatif) défaut : Groq
//    TRANSCRIPTION_MODELE   (facultatif) défaut : whisper-large-v3
//  SUPABASE_URL, SUPABASE_ANON_KEY et SUPABASE_SERVICE_ROLE_KEY sont
//  fournis par Supabase.
//
//  Déploiement : « Verify JWT » désactivé (la fonction vérifie elle-même).
// =====================================================================

import Anthropic from 'npm:@anthropic-ai/sdk@1.17.0'
import { zodOutputFormat } from 'npm:@anthropic-ai/sdk@1.17.0/helpers/zod'
import { z } from 'npm:zod@4.6.7'

const SUPABASE_URL = Deno.env.get('SUPABASE_URL') ?? ''
const ANON = Deno.env.get('SUPABASE_ANON_KEY') ?? ''
const SERVICE_ROLE = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? ''
const TRANSCRIPTION_URL = Deno.env.get('TRANSCRIPTION_URL') || 'https://api.groq.com/openai/v1/audio/transcriptions'
const TRANSCRIPTION_MODELE = Deno.env.get('TRANSCRIPTION_MODELE') || 'whisper-large-v3'
const TRANSCRIPTION_CLE = (Deno.env.get('TRANSCRIPTION_CLE') ?? '').trim()
const BASE = { apikey: SERVICE_ROLE, Authorization: `Bearer ${SERVICE_ROLE}` }
const DUREE_MIN_S = 60          // en dessous, pas d'analyse (répondeur, raccroché)

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}
const reponse = (statut: number, corps: unknown) =>
  new Response(JSON.stringify(corps), { status: statut, headers: { ...CORS, 'Content-Type': 'application/json' } })

// Le bilan attendu de Claude.
const Bilan = z.object({
  note: z.number().int().describe('Note de l’appel de 1 à 10'),
  resume: z.string().describe('Ce qui s’est passé, en 2 ou 3 phrases'),
  points_positifs: z.array(z.string()),
  points_negatifs: z.array(z.string()),
  objections: z.array(z.object({
    objection: z.string(),
    reponse_du_sales: z.string(),
    bien_traitee: z.boolean(),
  })),
  vente_proposee: z.boolean().describe('Le sales a-t-il clairement proposé l’offre ?'),
  prochaine_etape: z.string(),
  conseil: z.string().describe('Le conseil le plus utile pour le sales'),
})

async function lireAppel(id: string) {
  const r = await fetch(`${SUPABASE_URL}/rest/v1/webi_appels?id=eq.${encodeURIComponent(id)}&select=*`, { headers: BASE })
  const [a] = r.ok ? await r.json() : []
  return a
}
async function majAppel(id: string, champs: Record<string, unknown>) {
  const r = await fetch(`${SUPABASE_URL}/rest/v1/webi_appels?id=eq.${id}`, {
    method: 'PATCH', headers: { ...BASE, 'Content-Type': 'application/json', Prefer: 'return=minimal' },
    body: JSON.stringify(champs),
  })
  if (!r.ok) console.error('Mise à jour impossible', r.status, (await r.text()).slice(0, 200))
}

// Qui appelle : la clé de service (le webhook) ou un administrateur connecté.
async function autorise(req: Request): Promise<boolean> {
  const jeton = (req.headers.get('authorization') ?? '').replace(/^Bearer\s+/i, '').trim()
  if (!jeton) return false
  if (jeton === SERVICE_ROLE) return true
  const r = await fetch(`${SUPABASE_URL}/rest/v1/rpc/is_admin`, {
    method: 'POST', headers: { apikey: ANON, Authorization: `Bearer ${jeton}`, 'Content-Type': 'application/json' }, body: '{}',
  })
  return r.ok && (await r.json()) === true
}

async function transcrire(chemin: string): Promise<string> {
  if (!TRANSCRIPTION_CLE) throw new Error('Clé de transcription absente (secret TRANSCRIPTION_CLE)')
  const audio = await fetch(`${SUPABASE_URL}/storage/v1/object/appels/${chemin}`, { headers: BASE })
  if (!audio.ok) throw new Error(`Enregistrement introuvable (${audio.status})`)
  const blob = await audio.blob()
  const form = new FormData()
  form.append('file', blob, chemin.split('/').pop() || 'appel.mp3')
  form.append('model', TRANSCRIPTION_MODELE)
  form.append('language', 'fr')
  form.append('response_format', 'json')
  const r = await fetch(TRANSCRIPTION_URL, { method: 'POST', headers: { Authorization: `Bearer ${TRANSCRIPTION_CLE}` }, body: form })
  if (!r.ok) throw new Error(`Transcription refusée (${r.status}) : ${(await r.text()).slice(0, 200)}`)
  const d = await r.json()
  const texte = String(d.text ?? '').trim()
  if (!texte) throw new Error('Transcription vide')
  return texte
}

// Le contexte de l'appel : qui, quand, et ce que le sales a noté.
async function contexte(a: Record<string, any>): Promise<string> {
  const lignes = [`Durée de l'appel : ${a.duree_s ? Math.round(a.duree_s / 60) + ' min' : 'inconnue'}.`]
  if (a.sales_nom) lignes.push(`Sales : ${a.sales_nom}.`)
  if (a.rdv_id) {
    const r = await fetch(`${SUPABASE_URL}/rest/v1/webi_rdv?id=eq.${a.rdv_id}&select=prenom,issue,formule,budget,note`, { headers: BASE })
    const [v] = r.ok ? await r.json() : []
    if (v) {
      lignes.push(`Prospect : ${v.prenom}.`)
      if (v.budget) lignes.push(`Réponse du prospect sur la page (« prêt à investir un budget de 50 € minimum pour l’outil IA du challenge ») : ${v.budget}.`)
      if (v.issue && v.issue !== 'a_venir') lignes.push(`Résultat noté par le sales dans le CRM : ${v.issue}${v.formule ? ' (' + v.formule + ')' : ''}.`)
      if (v.note) lignes.push(`Notes du sales : ${String(v.note).slice(0, 1000)}`)
    }
  }
  return lignes.join('\n')
}

async function analyser(id: string, refaire: boolean) {
  const a = await lireAppel(id)
  if (!a) return { ok: false, erreur: 'appel introuvable' }
  if (!a.audio_path) return { ok: false, erreur: 'pas d’enregistrement' }
  if (a.statut && a.statut !== 'ANSWERED' || (a.duree_s ?? DUREE_MIN_S) < DUREE_MIN_S) {
    await majAppel(id, { bilan_statut: 'ignore', bilan_erreur: 'Appel trop court ou non décroché' })
    return { ok: true, ignore: true }
  }
  // Une analyse déjà faite, ou en cours depuis moins de 5 min : on ne relance pas.
  const enCours = a.bilan_statut === 'en_cours' && a.bilan_debut && Date.now() - Date.parse(a.bilan_debut) < 5 * 60_000
  if (!refaire && (a.bilan_statut === 'fait' || enCours)) return { ok: true, deja: true }

  await majAppel(id, { bilan_statut: 'en_cours', bilan_erreur: null, bilan_debut: new Date().toISOString() })
  try {
    const ia = await fetch(`${SUPABASE_URL}/rest/v1/webi_ia?id=eq.1&select=consignes,modele`, { headers: BASE })
    const [reglage] = ia.ok ? await ia.json() : []
    const consignes = String(reglage?.consignes ?? '').trim()
    if (!consignes) throw new Error('Consignes d’analyse vides : remplis-les dans Réglages')

    let transcription = a.transcription as string | null
    if (!transcription || refaire) {
      transcription = await transcrire(a.audio_path)
      await majAppel(id, { transcription })
    }

    const client = new Anthropic()
    const msg = await client.messages.parse({
      model: reglage.modele || 'claude-haiku-5-5',
      max_tokens: 8000,
      output_config: { effort: 'low', format: zodOutputFormat(Bilan) },
      system: consignes,
      messages: [{
        role: 'user',
        content: `${await contexte(a)}\n\nTranscription automatique de l'appel :\n<transcription>\n${transcription}\n</transcription>`,
      }],
    })
    if (msg.stop_reason === 'refusal') throw new Error('Analyse refusée par le modèle')
    if (msg.stop_reason === 'max_tokens') throw new Error('Analyse coupée (trop longue)')
    const bilan = msg.parsed_output
    if (!bilan) throw new Error('Réponse du modèle illisible')
    bilan.note = Math.min(10, Math.max(1, Math.round(bilan.note)))
    await majAppel(id, {
      bilan: { ...bilan, modele: msg.model, jetons: { entree: msg.usage.input_tokens, sortie: msg.usage.output_tokens } },
      bilan_at: new Date().toISOString(), bilan_statut: 'fait', bilan_erreur: null,
    })
    return { ok: true }
  } catch (e) {
    const m = e instanceof Anthropic.APIError ? `Claude a répondu ${e.status ?? ''} : ${e.message}` : String(e instanceof Error ? e.message : e)
    console.error('Analyse impossible', id, m)
    await majAppel(id, { bilan_statut: 'erreur', bilan_erreur: m.slice(0, 300) })
    return { ok: false, erreur: m }
  }
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: CORS })
  if (req.method !== 'POST') return reponse(405, { erreur: 'POST attendu' })
  if (!(await autorise(req))) return reponse(401, { erreur: 'non autorisé' })
  let corps: { id?: string; refaire?: boolean } = {}
  try { corps = await req.json() } catch { /* corps vide */ }
  if (!corps.id || !/^[0-9a-f-]{36}$/i.test(corps.id)) return reponse(400, { erreur: 'id attendu' })
  const res = await analyser(corps.id, !!corps.refaire)
  return reponse(res.ok ? 200 : 422, res)
})
