-- =====================================================================
--  Sirius — 36. Webinaire : une facture par vente
--  À lancer APRÈS 32 à 35. Rejouable.
--
--  Comme dans le CRM principal : dès qu'un appel passe en vente (Mensuel
--  Builder, Annuel Starter ou Annuel Builder), il apparaît dans l'onglet
--  Factures du sales, qui y dépose la facture de paiement (PDF ou photo).
--  Une vente, une facture. Les admins les voient toutes ; un sales ne
--  voit que les siennes.
--
--  Les fichiers vont dans un seau privé à part, « factures-webinaire » :
--  les comptes du webinaire ne sont pas des comptes du CRM principal, ils
--  n'ont aucun accès au seau « factures » de celui-ci.
-- =====================================================================

-- Un sales du webinaire (ou un admin).
create or replace function public.webi_est_sales()
returns boolean
language sql stable security definer set search_path = public
as $$ select exists (select 1 from public.webi_sales where user_id = auth.uid()) $$;
revoke all on function public.webi_est_sales() from public, anon;
grant execute on function public.webi_est_sales() to authenticated;

-- ---------------------------------------------------------------------
-- 1. Le seau : privé, lu par lien signé. Le premier dossier du chemin
--    est l'identifiant du sales.
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit)
values ('factures-webinaire', 'factures-webinaire', false, 20971520)   -- 20 Mo
on conflict (id) do update set public = false, file_size_limit = 20971520;

drop policy if exists "webi facture deposee" on storage.objects;
create policy "webi facture deposee" on storage.objects
  for insert to authenticated with check (
    bucket_id = 'factures-webinaire'
    and public.webi_est_sales()
    and (storage.foldername(name))[1] = auth.uid()::text
  );

drop policy if exists "webi facture lue" on storage.objects;
create policy "webi facture lue" on storage.objects
  for select to authenticated using (
    bucket_id = 'factures-webinaire'
    and (public.is_admin() or (storage.foldername(name))[1] = auth.uid()::text)
  );

drop policy if exists "webi facture retiree" on storage.objects;
create policy "webi facture retiree" on storage.objects
  for delete to authenticated using (
    bucket_id = 'factures-webinaire'
    and (public.is_admin() or (storage.foldername(name))[1] = auth.uid()::text)
  );

-- ---------------------------------------------------------------------
-- 2. La table
-- ---------------------------------------------------------------------
create table if not exists public.webi_factures (
  id         bigint generated always as identity primary key,
  rdv_id     uuid not null unique references public.webi_rdv (id) on delete cascade,
  sales_id   uuid not null references auth.users (id) on delete cascade default auth.uid(),
  file_path  text not null,
  file_name  text,
  taille     int,
  created_at timestamptz not null default now()
);
create index if not exists webi_factures_sales on public.webi_factures (sales_id);

alter table public.webi_factures enable row level security;

drop policy if exists "webi facture lue" on public.webi_factures;
create policy "webi facture lue" on public.webi_factures
  for select to authenticated using (sales_id = auth.uid() or public.is_admin());

-- On ne dépose une facture que pour une vente qu'on a soi-même conclue.
drop policy if exists "webi facture deposee" on public.webi_factures;
create policy "webi facture deposee" on public.webi_factures
  for insert to authenticated with check (
    sales_id = auth.uid()
    and exists (select 1 from public.webi_rdv v
                 where v.id = webi_factures.rdv_id and v.sales_id = auth.uid() and v.issue = 'base44')
  );

-- Redéposer remplace (second temps de l'upsert).
drop policy if exists "webi facture remplacee" on public.webi_factures;
create policy "webi facture remplacee" on public.webi_factures
  for update to authenticated
  using (sales_id = auth.uid())
  with check (
    sales_id = auth.uid()
    and exists (select 1 from public.webi_rdv v
                 where v.id = webi_factures.rdv_id and v.sales_id = auth.uid() and v.issue = 'base44')
  );

drop policy if exists "webi facture retiree" on public.webi_factures;
create policy "webi facture retiree" on public.webi_factures
  for delete to authenticated using (sales_id = auth.uid() or public.is_admin());

revoke all on public.webi_factures from anon, authenticated;
grant select, insert, update, delete on public.webi_factures to authenticated;

notify pgrst, 'reload schema';

-- Vérification
select count(*) as factures from public.webi_factures;
