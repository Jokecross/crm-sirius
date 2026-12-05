-- =====================================================================
--  34 · Les appels Onoff du challenge, et leur analyse par l'IA
--
--  À la fin de chaque appel, Onoff envoie le journal de l'appel (et le
--  lien de son enregistrement) à la fonction onoff-webhook, qui le range
--  ici. L'appel est rattaché tout seul au rendez-vous du prospect, par
--  son numéro. L'enregistrement d'un appel rattaché est copié chez nous
--  (bucket privé « appels ») : on ne dépend plus du lien d'Onoff.
--
--  Ensuite, la fonction appel-analyse transcrit l'enregistrement et le
--  fait analyser par Claude (points forts, points faibles, objections…),
--  selon les consignes rangées dans webi_ia (modifiables dans Réglages).
--
--  Réservé aux administrateurs : les sales ne voient rien de ces tables.
--  Re-jouable sans risque.
-- =====================================================================

create table if not exists public.webi_appels (
  id            uuid primary key default gen_random_uuid(),
  recu_at       timestamptz not null default now(),
  onoff_id      text not null unique,          -- identifiant du journal chez Onoff
  evenement     text,                          -- CDR | VM | RECORDING
  sales_nom     text,
  sales_email   text,
  sales_numero  text,
  numero        text,                          -- le numéro du prospect, tel qu'Onoff l'envoie
  sens          text,                          -- INBOUND | OUTBOUND
  statut        text,                          -- ANSWERED, MISSED_CALL, BUSY…
  debut         timestamptz,
  fin           timestamptz,
  duree_s       int,
  notes         text,
  audio_url     text,                          -- le lien d'Onoff (peut expirer)
  audio_path    text,                          -- la copie chez nous, dans le bucket « appels »
  audio_erreur  text,
  rdv_id        uuid references public.webi_rdv (id) on delete set null,
  sales_id      uuid references auth.users (id) on delete set null,
  brut          jsonb,
  -- L'analyse
  transcription text,
  bilan         jsonb,                         -- l'analyse de l'IA
  bilan_at      timestamptz
);
alter table public.webi_appels add column if not exists bilan_statut text;   -- en_cours | fait | erreur | ignore
alter table public.webi_appels add column if not exists bilan_erreur text;
alter table public.webi_appels add column if not exists bilan_debut  timestamptz;
create index if not exists webi_appels_rdv on public.webi_appels (rdv_id);
create index if not exists webi_appels_debut on public.webi_appels (debut);

-- Les 9 derniers chiffres d'un numéro : « +33 6 12 34 56 78 », « 0612345678 »
-- et « 0033612345678 » donnent la même clé.
create or replace function public.webi_tel_cle(t text)
returns text language sql immutable
as $$ select nullif(right(regexp_replace(coalesce(t, ''), '\D', '', 'g'), 9), '') $$;

create index if not exists webi_rdv_tel_cle on public.webi_rdv (public.webi_tel_cle(telephone));

-- Le rattachement : le rendez-vous de ce numéro le plus proche de l'heure
-- de l'appel (un prospect rappelé plus tard reste sur le même rendez-vous).
create or replace function public.webi_appel_rattacher()
returns trigger language plpgsql security definer set search_path = public
as $$
declare r record;
begin
  if new.rdv_id is null and length(public.webi_tel_cle(new.numero)) >= 6 then
    select id, sales_id into r
      from public.webi_rdv
     where public.webi_tel_cle(telephone) = public.webi_tel_cle(new.numero)
       and issue <> 'annule'
     order by abs(extract(epoch from debut - coalesce(new.debut, now())))
     limit 1;
    if found then
      new.rdv_id := r.id;
      new.sales_id := r.sales_id;
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists webi_appel_rattacher on public.webi_appels;
create trigger webi_appel_rattacher before insert or update of numero, debut on public.webi_appels
  for each row execute function public.webi_appel_rattacher();

-- Droits : lecture admin seulement ; l'écriture passe par la fonction
-- onoff-webhook (clé de service).
alter table public.webi_appels enable row level security;
drop policy if exists "admin lit les appels" on public.webi_appels;
create policy "admin lit les appels" on public.webi_appels
  for select to authenticated using (public.is_admin());
revoke all on public.webi_appels from anon, authenticated;
grant select on public.webi_appels to authenticated;
revoke all on function public.webi_appel_rattacher() from public, anon, authenticated;

-- Les consignes de l'analyse (le « prompt »), admin seulement.
create table if not exists public.webi_ia (
  id         int primary key default 1 check (id = 1),
  consignes  text not null default '',
  modele     text not null default 'claude-haiku-5-5',
  updated_at timestamptz not null default now()
);
insert into public.webi_ia (id) values (1) on conflict (id) do nothing;
alter table public.webi_ia enable row level security;
drop policy if exists "admin lit les consignes" on public.webi_ia;
create policy "admin lit les consignes" on public.webi_ia
  for select to authenticated using (public.is_admin());
drop policy if exists "admin change les consignes" on public.webi_ia;
create policy "admin change les consignes" on public.webi_ia
  for update to authenticated using (public.is_admin()) with check (public.is_admin());
revoke all on public.webi_ia from anon, authenticated;
grant select on public.webi_ia to authenticated;
grant update (consignes, updated_at) on public.webi_ia to authenticated;

-- Les enregistrements : bucket privé, écoutés par lien signé, admin seulement.
insert into storage.buckets (id, name, public, file_size_limit)
values ('appels', 'appels', false, 104857600)   -- 100 Mo par fichier
on conflict (id) do update set public = false, file_size_limit = 104857600;

drop policy if exists "admin ecoute les appels" on storage.objects;
create policy "admin ecoute les appels" on storage.objects
  for select to authenticated using (bucket_id = 'appels' and public.is_admin());

notify pgrst, 'reload schema';

-- Vérification
select count(*) as appels_recus from public.webi_appels;
