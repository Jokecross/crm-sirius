-- Webinaire : un sales prioritaire à égalité d'appels (06/12).
-- La règle reste « le moins d'appels sur la campagne d'abord » ; un sales
-- prioritaire passe seulement devant ceux qui en ont autant que lui, donc il
-- n'a jamais plus d'un appel d'avance sur les autres sales libres.

alter table public.webi_sales add column if not exists prioritaire boolean not null default false;

create or replace function public.webi_reserver(p_debut timestamp with time zone, p_prenom text, p_nom text, p_email text, p_telephone text, p_budget text DEFAULT NULL::text, p_page_url text DEFAULT NULL::text, p_source text DEFAULT NULL::text, p_utm jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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

  -- Une réservation à la fois : vérification, choix du sales et
  -- insertion ne se croisent jamais.
  perform pg_advisory_xact_lock(hashtext('rdv:webinaire'));

  -- Un même numéro n'a qu'un appel à venir.
  select v.debut into deja from public.webi_rdv v
   where v.telephone = tel and v.issue = 'a_venir' and v.debut > now() - interval '1 hour'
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
    (select count(*) from public.webi_rdv v where v.sales_id = w.user_id and v.issue <> 'annule'),
    -- 2. à égalité, le sales prioritaire passe devant
    w.prioritaire desc,
    -- 3. puis le moins d'appels ce jour-là (heure de Paris)
    (select count(*) from public.webi_rdv v where v.sales_id = w.user_id and v.issue <> 'annule'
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

-- Valentin, le sales prioritaire.
update public.webi_sales set prioritaire = true where user_id = '8ea762d5-98dd-4667-85f5-eea13a430cf7';
