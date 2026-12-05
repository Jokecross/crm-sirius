-- =====================================================================
--  Sirius — 33. Webinaire : messages au prospect, appels recalés, grille
--  À lancer APRÈS 32-webinaire.sql. Rejouable.
--
--  Messages : à chaque rendez-vous, le sales envoie trois messages
--  WhatsApp depuis le CRM — la confirmation dès la réservation, un
--  rappel 1 h avant, un rappel 30 min avant. Le CRM prépare le texte
--  (modèles modifiables par un admin) ; la base retient l'heure d'envoi.
--
--  Recaler : le prospect prévient qu'il ne sera pas là → le sales
--  déplace l'appel sur un autre créneau. L'ancien redevient réservable
--  tout seul, et les trois messages sont à renvoyer pour la nouvelle heure.
--
--  Grille : un admin choisit un créneau toutes les 20, 25 ou 30 min.
--  Les plages de chacun sont gardées (de… à…) et redécoupées.
-- =====================================================================

-- Si la mise à jour « appels de 20 min » n'est pas encore passée.
alter table public.webi_reglages add column if not exists appel_min int not null default 20
  check (appel_min between 5 and 120);

-- Les modèles de message. {prenom} = le prospect, {sales} = le sales,
-- {jour} = « dimanche 6 décembre », {heure} = « 21:30 ».
alter table public.webi_reglages
  add column if not exists msg_confirmation text not null default
    'Salut {prenom} ! C''est {sales}, de l''équipe d''Anthony Sirius (IA Money Club). Je te confirme notre appel {jour} à {heure} (heure de Paris) : je t''appellerai sur ce numéro. Si tu as un empêchement, dis-le-moi ici et on trouve un autre créneau.',
  add column if not exists msg_rappel_1h text not null default
    'Salut {prenom}, petit rappel : on s''appelle dans 1 heure, à {heure} (heure de Paris). À tout à l''heure !',
  add column if not exists msg_rappel_30 text not null default
    '{prenom}, on s''appelle dans 30 minutes, à {heure}. N''oublie pas, je t''appelle sur ce numéro.';
grant update (msg_confirmation, msg_rappel_1h, msg_rappel_30) on public.webi_reglages to authenticated;

alter table public.webi_rdv
  add column if not exists msg_confirmation_at timestamptz,
  add column if not exists msg_rappel_1h_at    timestamptz,
  add column if not exists msg_rappel_30_at    timestamptz,
  add column if not exists recale_de           timestamptz,   -- l'heure d'avant le dernier recalage
  add column if not exists recale_at           timestamptz,   -- quand il a été recalé
  add column if not exists recales             int not null default 0;

-- « Time waster » : le prospect est venu à l'appel, mais ce n'était pas
-- un vrai prospect (ni budget ni projet). À part de « Pas intéressé ».
alter table public.webi_rdv drop constraint if exists webi_rdv_issue_check;
alter table public.webi_rdv add constraint webi_rdv_issue_check
  check (issue in ('a_venir', 'pas_venu', 'a_rappeler', 'base44', 'skool', 'refus', 'time_waster', 'annule'));

-- Un sales coche ses messages envoyés sur ses propres rendez-vous
-- (la règle « l'issue de ses rendez-vous » s'applique).
grant update (msg_confirmation_at, msg_rappel_1h_at, msg_rappel_30_at) on public.webi_rdv to authenticated;

-- ---------------------------------------------------------------------
--  Recaler un appel
--  p_sales : réservé aux administrateurs (donner l'appel à quelqu'un
--  d'autre en même temps). Un sales ne recale que ses propres appels.
-- ---------------------------------------------------------------------
create or replace function public.webi_recaler(p_rdv uuid, p_debut timestamptz, p_sales uuid default null)
returns jsonb
language plpgsql volatile security definer set search_path = public
as $$
declare
  v   public.webi_rdv;
  r   public.webi_reglages;
  qui uuid;
begin
  -- Une modification à la fois, comme les réservations.
  perform pg_advisory_xact_lock(hashtext('rdv:webinaire'));

  select * into v from public.webi_rdv where id = p_rdv;
  if v.id is null then
    raise exception 'Rendez-vous introuvable.' using errcode = 'P0001';
  end if;
  if not (v.sales_id = auth.uid() or public.is_admin()) then
    raise exception 'Ce rendez-vous n''est pas à toi.' using errcode = '42501';
  end if;
  qui := coalesce(p_sales, v.sales_id);
  if qui is distinct from v.sales_id and not public.is_admin() then
    raise exception 'Seul un administrateur peut donner l''appel à quelqu''un d''autre.' using errcode = '42501';
  end if;
  if not exists (select 1 from public.webi_sales where user_id = qui) then
    raise exception 'Ce sales ne fait pas partie du webinaire.' using errcode = 'P0001';
  end if;

  select * into r from public.webi_reglages where id = 1;
  if p_debut < now() then
    raise exception 'Choisis une heure à venir.' using errcode = 'P0001';
  end if;
  if p_debut < r.debut or p_debut >= r.fin then
    raise exception 'Cette heure est en dehors des réservations du webinaire.' using errcode = 'P0001';
  end if;
  if extract(second from p_debut) <> 0 or mod(extract(minute from p_debut)::int, 5) <> 0 then
    raise exception 'Choisis une heure ronde (toutes les 5 min).' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.webi_rdv x
             where x.sales_id = qui and x.id <> v.id and x.issue <> 'annule'
               and x.debut > p_debut - make_interval(mins => r.duree_min + r.pause_min)
               and x.debut < p_debut + make_interval(mins => r.duree_min + r.pause_min)) then
    raise exception 'Il y a déjà un appel à cette heure-là.' using errcode = 'P0001';
  end if;

  -- Le nouveau créneau devient une dispo s'il ne l'était pas.
  insert into public.webi_dispos (user_id, debut) values (qui, p_debut) on conflict do nothing;

  update public.webi_rdv set
    debut = p_debut,
    fin = p_debut + make_interval(mins => r.appel_min),
    sales_id = qui,
    recale_de = v.debut,
    recale_at = now(),
    recales = v.recales + 1,
    issue = 'a_venir',
    msg_confirmation_at = null,
    msg_rappel_1h_at = null,
    msg_rappel_30_at = null
  where id = v.id;

  return jsonb_build_object('ok', true, 'debut', p_debut, 'sales', qui);
end;
$$;
revoke all on function public.webi_recaler(uuid, timestamptz, uuid) from public, anon;
grant execute on function public.webi_recaler(uuid, timestamptz, uuid) to authenticated;

-- ---------------------------------------------------------------------
--  Changer la grille (admins) : un créneau toutes les p_min minutes.
--  Les créneaux qui se suivent forment une plage (de… à…) ; chaque
--  plage est redécoupée à partir de son début, sans dépasser sa fin
--  (un aller-retour 30 → 25 → 30 retombe sur les mêmes créneaux).
--  Refusé si des appels sont déjà réservés.
-- ---------------------------------------------------------------------
create or replace function public.webi_changer_grille(p_min int)
returns jsonb
language plpgsql volatile security definer set search_path = public
as $$
declare
  r public.webi_reglages;
  n int;
begin
  if not public.is_admin() then
    raise exception 'Réservé aux administrateurs.' using errcode = '42501';
  end if;
  if p_min not between 10 and 60 then
    raise exception 'Choisis entre 10 et 60 minutes.' using errcode = 'P0001';
  end if;
  perform pg_advisory_xact_lock(hashtext('rdv:webinaire'));
  if exists (select 1 from public.webi_rdv where issue <> 'annule') then
    raise exception 'Des appels sont déjà réservés : la grille ne se change plus.' using errcode = 'P0001';
  end if;
  select * into r from public.webi_reglages where id = 1;

  drop table if exists _plages;
  create temp table _plages on commit drop as
  with s as (
    select user_id, debut,
           debut - (row_number() over (partition by user_id order by debut))::int * make_interval(mins => r.duree_min) as ilot
    from public.webi_dispos
  )
  -- Les dispos se posent à la demi-heure : la fin de la plage est le
  -- dernier créneau + sa durée, arrondi à la demi-heure suivante.
  select user_id, min(debut) as de,
         to_timestamp(ceil(extract(epoch from max(debut) + make_interval(mins => r.duree_min)) / 1800) * 1800) as a
  from s group by user_id, ilot;

  delete from public.webi_dispos;
  update public.webi_reglages set duree_min = p_min where id = 1;
  insert into public.webi_dispos (user_id, debut)
  select p.user_id, g
  from _plages p
  cross join lateral generate_series(p.de, p.a - make_interval(mins => p_min), make_interval(mins => p_min)) g
  on conflict do nothing;
  get diagnostics n = row_count;
  return jsonb_build_object('ok', true, 'grille', p_min, 'creneaux', n);
end;
$$;
revoke all on function public.webi_changer_grille(int) from public, anon;
grant execute on function public.webi_changer_grille(int) to authenticated;

notify pgrst, 'reload schema';

-- Vérification : les nouvelles colonnes.
select table_name, column_name from information_schema.columns
 where table_schema = 'public' and table_name in ('webi_rdv', 'webi_reglages')
   and column_name like any (array['msg_%', 'recale%'])
 order by 1, 2;
