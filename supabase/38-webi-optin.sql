-- =====================================================================
--  Sirius — webinaire : l'onglet « Opt-in » des sales
--  À coller dans Supabase → SQL Editor → New query → Run. Rejouable.
--
--  Des inscrits du live qui n'ont pas réservé d'appel sont confiés aux
--  sales, qui les appellent eux-mêmes. Ils vivent dans webi_rdv (même
--  fiche, mêmes statuts, follow-up, ventes, factures, commissions) avec
--  optin = true. Ils n'ont pas d'heure d'appel : ils ne prennent aucun
--  créneau, ne déclenchent aucun message de rappel et restent en dehors
--  des statistiques des appels réservés (présence, closing…).
-- =====================================================================

alter table public.webi_rdv add column if not exists optin boolean not null default false;
-- Ce qu'on sait du live : temps passé, pays, source (pour trier et donner du contexte).
alter table public.webi_rdv add column if not exists optin_infos jsonb;
create index if not exists webi_rdv_optin_idx on public.webi_rdv (sales_id) where optin;

-- Les créneaux libres : un opt-in n'occupe aucun créneau.
create or replace function public.webi_libres(p_user uuid)
 returns setof timestamp with time zone
 language sql stable security definer set search_path to 'public'
as $function$
  select d.debut
  from public.webi_dispos d
  join public.webi_sales w on w.user_id = d.user_id
  left join public.staff s on s.user_id = d.user_id
  cross join public.webi_reglages r
  where d.user_id = p_user
    and s.actif is distinct from false          -- un membre du CRM désactivé ne prend plus d'appels
    and d.debut >= r.debut and d.debut < r.fin
    and d.debut >= now() + make_interval(mins => r.preavis_min)
    -- ni le même créneau, ni un appel trop proche : durée + pause de part et d'autre
    and not exists (select 1 from public.webi_rdv v
                    where v.sales_id = d.user_id and v.issue <> 'annule' and not v.optin
                      and v.debut > d.debut - make_interval(mins => r.duree_min + r.pause_min)
                      and v.debut < d.debut + make_interval(mins => r.duree_min + r.pause_min));
$function$;

-- La réservation : les opt-in ne comptent ni comme « appel déjà réservé »,
-- ni dans la charge des sales pour la répartition.
create or replace function public.webi_reserver(p_debut timestamp with time zone, p_prenom text, p_nom text, p_email text, p_telephone text, p_budget text default null::text, p_page_url text default null::text, p_source text default null::text, p_utm jsonb default null::jsonb)
 returns jsonb
 language plpgsql security definer set search_path to 'public'
as $function$
declare
  r     public.webi_reglages;
  qui   uuid;
  deja  timestamptz;
  tel   text := regexp_replace(coalesce(p_telephone, ''), '[^0-9+]', '', 'g');
  jour0 timestamptz := date_trunc('day', p_debut at time zone 'Europe/Paris') at time zone 'Europe/Paris';
begin
  if coalesce(btrim(p_prenom), '') = '' or length(p_prenom) > 80 then
    raise exception 'Indique ton prénom.' using errcode = 'P0001';
  end if;
  if length(regexp_replace(tel, '\D', '', 'g')) not between 8 and 15 then
    raise exception 'Ce numéro de téléphone n''est pas valide.' using errcode = 'P0001';
  end if;
  if p_email is not null and btrim(p_email) <> '' and btrim(p_email) !~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    raise exception 'Cette adresse e-mail n''est pas valide.' using errcode = 'P0001';
  end if;
  if p_budget is not null and p_budget not in ('oui', 'plus_tard', 'non') then
    p_budget := null;
  end if;

  perform pg_advisory_xact_lock(hashtext('rdv:webinaire'));

  select v.debut into deja from public.webi_rdv v
   where v.telephone = tel and v.issue = 'a_venir' and not v.optin and v.debut > now() - interval '1 hour'
   limit 1;
  if deja is not null then
    raise exception 'Tu as déjà un appel réservé le % à %. On t''appelle à l''heure prévue.',
      to_char(deja at time zone 'Europe/Paris', 'DD/MM'),
      replace(to_char(deja at time zone 'Europe/Paris', 'HH24:MI'), ':', ' h ')
      using errcode = 'P0001';
  end if;

  select w.user_id into qui
  from public.webi_sales w
  where exists (select 1 from public.webi_libres(w.user_id) l where l = p_debut)
  order by
    -- 1. le moins d'appels sur toute la campagne
    (select count(*) from public.webi_rdv v where v.sales_id = w.user_id and v.issue <> 'annule' and not v.optin),
    -- 2. à égalité, le sales prioritaire passe devant
    w.prioritaire desc,
    -- 3. puis le moins d'appels ce jour-là (heure de Paris)
    (select count(*) from public.webi_rdv v where v.sales_id = w.user_id and v.issue <> 'annule' and not v.optin
       and v.debut >= jour0 and v.debut < jour0 + interval '1 day'),
    random()
  limit 1;

  if qui is null then
    raise exception 'Ce créneau vient d''être pris. Choisis-en un autre.' using errcode = 'P0001';
  end if;

  select * into r from public.webi_reglages where id = 1;

  insert into public.webi_rdv (debut, fin, sales_id, prenom, nom, email, telephone, budget, page_url, source, utm)
  values (p_debut, p_debut + make_interval(mins => r.appel_min), qui,
          left(btrim(p_prenom), 80), left(nullif(btrim(p_nom), ''), 80),
          left(nullif(lower(btrim(p_email)), ''), 160), tel, p_budget,
          left(p_page_url, 500), left(p_source, 200),
          case when jsonb_typeof(p_utm) = 'object' then p_utm end);

  return jsonb_build_object('ok', true, 'debut', p_debut, 'duree', r.appel_min);
end;
$function$;

-- Le classement : une vente sur un opt-in compte comme une vente ; les
-- « présents » (base du taux de closing) restent les appels réservés.
create or replace function public.webi_classement()
 returns table(user_id uuid, prenom text, nom text, presents bigint, ventes bigint, skool bigint)
 language sql stable security definer set search_path to 'public'
as $function$
  select w.user_id, w.prenom, w.nom,
         count(*) filter (where v.issue not in ('a_venir', 'pas_venu', 'annule') and not v.optin) as presents,
         count(*) filter (where v.issue = 'base44') as ventes,
         count(*) filter (where v.issue = 'skool') as skool
  from public.webi_sales w
  left join public.webi_rdv v on v.sales_id = w.user_id
  where public.webi_membre()
  group by w.user_id, w.prenom, w.nom;
$function$;

notify pgrst, 'reload schema';

-- Vérification : les opt-in par sales.
select coalesce(w.prenom, '—') as sales, count(*) filter (where v.optin) as opt_in
  from public.webi_sales w left join public.webi_rdv v on v.sales_id = w.user_id
 group by 1 order by 2 desc, 1;
