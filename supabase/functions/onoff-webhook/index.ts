// =====================================================================
//  Webhook Onoff Business → CRM Sirius (appels du challenge)
//
//  Étape 1 : à la fin de chaque appel, Onoff envoie son journal (sales,
//  numéro du prospect, heure, durée, statut, lien de l'enregistrement).
//  On le range dans webi_appels ; la base le rattache toute seule au
//  rendez-vous du prospect, par son numéro (supabase/34-appels-onoff.sql).
//  L'enregistrement d'un appel rattaché est copié dans le bucket privé
//  « appels » : le lien d'Onoff peut expirer, notre copie reste. Puis la
//  fonction appel-analyse le transcrit et le fait analyser par l'IA.
//
//  Les SMS et les « début d'appel » sont ignorés : seuls les journaux
//  d'appel (CDR, VM, RECORDING) sont gardés.
//
//  Protection : Onoff envoie la clé dans l'en-tête X-API-KEY (champ
//  « Api key » de la console Onoff). Sans la bonne clé : refusé.
//  Onoff attend un 200 en moins de 10 s ; sinon il retente 4 fois. La
//  copie de l'audio se fait donc après la réponse.
//
//  Secret (Supabase → Edge Functions → Secrets) :
//    ONOFF_WEBHOOK_KEY   la clé, la même que dans la console Onoff
//  SUPABASE_URL et SUPABASE_SERVICE_ROLE_KEY sont fournis par Supabase.
//
//  Déploiement : « Verify JWT » désactivé.
// =====================================================================

declare const EdgeRuntime: { waitUntil(p: Promise<unknown>): void } | undefined

const CLE = (Deno.env.get('ONOFF_WEBHOOK_KEY') ?? '').trim()
const SUPABASE_URL = Deno.env.get('SUPABASE_URL') ?? ''
const SERVICE_ROLE = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? ''
const BASE = { apikey: SERVICE_ROLE, Authorization: `Bearer ${SERVICE_ROLE}` }

const reponse = (statut: number, corps: unknown) =>
  new Response(JSON.stringify(corps), { status: statut, headers: { 'Content-Type': 'application/json' } })

function egal(a: string, b: string): boolean {
  if (!a || a.length !== b.length) return false
  let d = 0
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i)
  return d === 0
}

const texte = (v: unknown, max = 300) => (typeof v === 'string' && v.trim() ? v.trim().slice(0, max) : typeof v === 'number' ? String(v) : null)

// Une date ISO, ou un nombre (secondes ou millisecondes).
function date(v: unknown): string | null {
  if (v === null || v === undefined || v === '') return null
  const n = typeof v === 'number' ? v : /^\d+$/.test(String(v)) ? Number(v) : NaN
  const d = Number.isFinite(n) ? new Date(n < 1e12 ? n * 1000 : n) : new Date(String(v))
  return isNaN(d.getTime()) ? null : d.toISOString()
}

function entier(v: unknown): number | null {
  const n = typeof v === 'number' ? v : Number(v)
  return Number.isFinite(n) && v !== null && v !== '' ? Math.round(n) : null
}

const EXT: Record<string, string> = {
  'audio/mpeg': 'mp3', 'audio/mp3': 'mp3', 'audio/wav': 'wav', 'audio/x-wav': 'wav', 'audio/wave': 'wav',
  'audio/ogg': 'ogg', 'audio/opus': 'opus', 'audio/mp4': 'm4a', 'audio/x-m4a': 'm4a', 'audio/aac': 'aac', 'audio/webm': 'webm',
}

async function majAppel(id: string, champs: Record<string, unknown>) {
  await fetch(`${SUPABASE_URL}/rest/v1/webi_appels?id=eq.${id}`, {
    method: 'PATCH', headers: { ...BASE, 'Content-Type': 'application/json', Prefer: 'return=minimal' },
    body: JSON.stringify(champs),
  })
}

// Copie l'enregistrement d'Onoff dans le bucket « appels ».
async function copierAudio(a: { id: string; onoff_id: string; rdv_id: string; audio_url: string }): Promise<boolean> {
  try {
    const r = await fetch(a.audio_url, { redirect: 'follow' })
    if (!r.ok) throw new Error(`Onoff a répondu ${r.status}`)
    const type = (r.headers.get('content-type') ?? '').split(';')[0].trim().toLowerCase()
    const extUrl = (new URL(a.audio_url).pathname.match(/\.([a-z0-9]{2,4})$/i)?.[1] ?? '').toLowerCase()
    const ext = EXT[type] ?? (extUrl || 'mp3')
    const octets = new Uint8Array(await r.arrayBuffer())
    if (octets.length < 1000) throw new Error(`fichier trop petit (${octets.length} octets, ${type || 'type inconnu'})`)
    const chemin = `${a.rdv_id}/${a.onoff_id.replace(/[^A-Za-z0-9_-]/g, '_')}.${ext}`
    const up = await fetch(`${SUPABASE_URL}/storage/v1/object/appels/${chemin}`, {
      method: 'POST',
      headers: { ...BASE, 'Content-Type': type.startsWith('audio/') ? type : 'audio/mpeg', 'x-upsert': 'true' },
      body: octets,
    })
    if (!up.ok) throw new Error(`stockage ${up.status} : ${(await up.text()).slice(0, 200)}`)
    await majAppel(a.id, { audio_path: chemin, audio_erreur: null })
    return true
  } catch (e) {
    console.error('Copie de l\'audio impossible', a.onoff_id, String(e))
    await majAppel(a.id, { audio_erreur: String(e).slice(0, 300) })
    return false
  }
}

// La transcription et l'analyse se font dans leur propre fonction.
async function lancerAnalyse(id: string) {
  const r = await fetch(`${SUPABASE_URL}/functions/v1/appel-analyse`, {
    method: 'POST', headers: { ...BASE, 'Content-Type': 'application/json' }, body: JSON.stringify({ id }),
  })
  if (!r.ok) console.error('Analyse non lancée', id, r.status, (await r.text()).slice(0, 200))
}

Deno.serve(async (req) => {
  const url = new URL(req.url)
  const cle = req.headers.get('x-api-key') ?? url.searchParams.get('cle') ?? ''
  if (!CLE || !egal(cle.trim(), CLE)) return reponse(401, { erreur: 'clé invalide' })
  if (req.method !== 'POST') return reponse(200, { ok: true })

  const brut = await req.text()
  if (brut.length > 1_000_000) return reponse(413, { erreur: 'trop gros' })
  let p: Record<string, unknown>
  try { p = JSON.parse(brut) } catch { return reponse(400, { erreur: 'JSON attendu' }) }

  // Seuls les journaux d'appel nous intéressent (pas les SMS, pas les débuts d'appel).
  const evenement = texte(p.eventName, 20)?.toUpperCase() ?? null
  const onoffId = texte(p.id, 200)
  if (!onoffId || !evenement || !['CDR', 'VM', 'RECORDING'].includes(evenement)) return reponse(200, { ok: true, ignore: true })

  // Un champ absent n'efface pas ce qu'un envoi précédent a apporté.
  const ligne: Record<string, unknown> = {
    onoff_id: onoffId, evenement,
    sales_nom: texte(p.onoffUserName), sales_email: texte(p.onoffUserEmail), sales_numero: texte(p.onoffUserNumber, 40),
    numero: texte(p.externalNumber, 40), sens: texte(p.callDirection, 20), statut: texte(p.callStatus, 30),
    debut: date(p.callStarted), fin: date(p.callEnded), duree_s: entier(p.callDuration),
    notes: texte(p.callNotes, 5000), audio_url: texte(p.callRecordingUrl ?? p.callRecording, 2000),
    brut: p,
  }
  for (const k of Object.keys(ligne)) if (ligne[k] === null) delete ligne[k]

  const r = await fetch(`${SUPABASE_URL}/rest/v1/webi_appels?on_conflict=onoff_id&select=id,onoff_id,rdv_id,audio_url,audio_path`, {
    method: 'POST',
    headers: { ...BASE, 'Content-Type': 'application/json', Prefer: 'resolution=merge-duplicates,return=representation' },
    body: JSON.stringify(ligne),
  })
  // Une erreur de la base : 500, et Onoff retentera.
  if (!r.ok) {
    console.error('Enregistrement impossible', r.status, (await r.text()).slice(0, 300))
    return reponse(500, { erreur: 'enregistrement impossible' })
  }
  const [a] = await r.json()
  if (a && a.rdv_id && a.audio_url && !a.audio_path) {
    const copie = copierAudio(a).then((ok) => ok ? lancerAnalyse(a.id) : undefined)
    if (typeof EdgeRuntime !== 'undefined') EdgeRuntime.waitUntil(copie)
    else await copie
  }
  return reponse(200, { ok: true })
})
