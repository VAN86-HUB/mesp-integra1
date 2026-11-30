-- =====================================================================
--  MESP ADMIN — v124 : module COURRIER (arrivée / départ, suivi, pièce jointe PDF)
--  À exécuter dans Supabase > SQL Editor (après portails_acces.sql). Ré-exécutable sans risque.
--
--  Tables (une par sujet) :
--    adm_acces        qui a accès à MESP ADMIN et avec quel niveau
--    adm_compteurs    compteur de numéros (ARR/2026/0001, DEP/2026/0001…)
--    adm_courriers    les courriers (1 ligne par courrier)
--    adm_suivi        historique d'un courrier (transmission, changement d'état…) — jamais modifiable
--  Stockage : bucket privé « courrier » (PDF, 10 Mo maximum par fichier)
--
--  Niveaux : responsable (tout, y compris supprimer et gérer les accès) ;
--            gestionnaire (enregistrer, transmettre, modifier) ; lecture (consulter seulement).
--  Les administrateurs de portails (portails_acces.admin) sont « responsable » d'office.
-- =====================================================================

create table if not exists public.adm_acces (
  code text primary key,
  nom text,
  niveau text not null check (niveau in ('responsable','gestionnaire','lecture')),
  updated_by text,
  updated_at timestamptz not null default now()
);

create or replace function public.adm_niveau() returns text
language sql stable security definer set search_path = public as $$
  select case when public.me_code() is null then null
              else coalesce((select a.niveau from public.adm_acces a where a.code = public.me_code()),
                            case when public.pt_est_admin() then 'responsable' end) end
$$;
grant execute on function public.adm_niveau() to authenticated;

create table if not exists public.adm_compteurs (cle text primary key, n integer not null default 0);

create table if not exists public.adm_courriers (
  id text primary key default replace(gen_random_uuid()::text, '-', ''),
  sens text not null check (sens in ('arrivee','depart')),
  numero text unique,
  annee integer not null default extract(year from now())::integer,
  date_courrier date not null default current_date,
  reference text,                       -- référence de la lettre (celle de l'expéditeur, ou la nôtre au départ)
  correspondant text not null,          -- expéditeur (arrivée) ou destinataire (départ)
  objet text not null,
  service text,                         -- service ou agent concerné à l'intérieur de la MESP
  priorite text not null default 'normale' check (priorite in ('normale','urgente','confidentielle')),
  statut text not null default 'recu' check (statut in ('recu','transmis','en_cours','traite','archive')),
  echeance date,
  observations text,
  fichier_path text, fichier_nom text, fichier_taille integer,
  created_by text, created_at timestamptz not null default now(),
  updated_by text, updated_at timestamptz not null default now()
);
create index if not exists adm_courriers_sens on public.adm_courriers (sens, date_courrier desc);
create index if not exists adm_courriers_statut on public.adm_courriers (statut);

create table if not exists public.adm_suivi (
  id bigint generated always as identity primary key,
  courrier_id text not null references public.adm_courriers(id) on delete cascade,
  action text not null,                 -- enregistre, transmis, statut, pdf, modifie
  vers text, note text,
  par text, par_nom text,
  at timestamptz not null default now()
);
create index if not exists adm_suivi_courrier on public.adm_suivi (courrier_id, at);

-- numéro automatique : ARR/2026/0001, DEP/2026/0001 (un compteur par sens et par année)
create or replace function public.adm_numero() returns trigger
language plpgsql security definer set search_path = public as $$
declare k text; v integer;
begin
  new.annee := extract(year from new.date_courrier)::integer;
  k := new.sens || new.annee;
  insert into public.adm_compteurs(cle, n) values (k, 1)
    on conflict (cle) do update set n = public.adm_compteurs.n + 1 returning n into v;
  new.numero := case new.sens when 'arrivee' then 'ARR' else 'DEP' end || '/' || new.annee || '/' || lpad(v::text, 4, '0');
  return new;
end $$;
drop trigger if exists adm_courriers_numero on public.adm_courriers;
create trigger adm_courriers_numero before insert on public.adm_courriers for each row execute function public.adm_numero();

create or replace function public.adm_maj() returns trigger
language plpgsql as $$ begin new.updated_at := now(); return new; end $$;
drop trigger if exists adm_courriers_maj on public.adm_courriers;
create trigger adm_courriers_maj before update on public.adm_courriers for each row execute function public.adm_maj();

-- ---------- sécurité ----------
alter table public.adm_acces enable row level security;
alter table public.adm_compteurs enable row level security;
alter table public.adm_courriers enable row level security;
alter table public.adm_suivi enable row level security;
revoke all on public.adm_compteurs from anon, authenticated;
grant select, insert, update, delete on public.adm_acces, public.adm_courriers to authenticated;
grant select, insert on public.adm_suivi to authenticated;

drop policy if exists adm_acces_r on public.adm_acces; drop policy if exists adm_acces_w on public.adm_acces;
create policy adm_acces_r on public.adm_acces for select to authenticated using (code = public.me_code() or public.adm_niveau() is not null);
create policy adm_acces_w on public.adm_acces for all to authenticated
  using (public.adm_niveau() = 'responsable' or public.pt_est_admin()) with check (public.adm_niveau() = 'responsable' or public.pt_est_admin());

drop policy if exists adm_courriers_r on public.adm_courriers; drop policy if exists adm_courriers_i on public.adm_courriers;
drop policy if exists adm_courriers_u on public.adm_courriers; drop policy if exists adm_courriers_d on public.adm_courriers;
create policy adm_courriers_r on public.adm_courriers for select to authenticated using (public.adm_niveau() is not null);
create policy adm_courriers_i on public.adm_courriers for insert to authenticated with check (public.adm_niveau() in ('responsable','gestionnaire'));
create policy adm_courriers_u on public.adm_courriers for update to authenticated
  using (public.adm_niveau() in ('responsable','gestionnaire')) with check (public.adm_niveau() in ('responsable','gestionnaire'));
create policy adm_courriers_d on public.adm_courriers for delete to authenticated using (public.adm_niveau() = 'responsable');

drop policy if exists adm_suivi_r on public.adm_suivi; drop policy if exists adm_suivi_i on public.adm_suivi;
create policy adm_suivi_r on public.adm_suivi for select to authenticated using (public.adm_niveau() is not null);
create policy adm_suivi_i on public.adm_suivi for insert to authenticated with check (public.adm_niveau() in ('responsable','gestionnaire'));

-- ---------- stockage des PDF ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('courrier', 'courrier', false, 10485760, array['application/pdf'])
on conflict (id) do update set public = false, file_size_limit = 10485760, allowed_mime_types = array['application/pdf'];

drop policy if exists courrier_lire on storage.objects; drop policy if exists courrier_ajouter on storage.objects;
drop policy if exists courrier_modifier on storage.objects; drop policy if exists courrier_supprimer on storage.objects;
create policy courrier_lire on storage.objects for select to authenticated
  using (bucket_id = 'courrier' and public.adm_niveau() is not null);
create policy courrier_ajouter on storage.objects for insert to authenticated
  with check (bucket_id = 'courrier' and public.adm_niveau() in ('responsable','gestionnaire'));
create policy courrier_modifier on storage.objects for update to authenticated
  using (bucket_id = 'courrier' and public.adm_niveau() in ('responsable','gestionnaire'))
  with check (bucket_id = 'courrier' and public.adm_niveau() in ('responsable','gestionnaire'));
create policy courrier_supprimer on storage.objects for delete to authenticated
  using (bucket_id = 'courrier' and public.adm_niveau() = 'responsable');

-- ---------- premier responsable : vous (10-056) ----------
insert into public.adm_acces(code, nom, niveau) values ('10-056', 'MUFWAR VAN', 'responsable')
on conflict (code) do update set niveau = excluded.niveau;

-- vérification
select 'adm_acces' t, count(*) from public.adm_acces union all select 'adm_courriers', count(*) from public.adm_courriers;
