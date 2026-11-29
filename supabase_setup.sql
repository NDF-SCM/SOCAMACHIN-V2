-- =====================================================
-- SOCAMACHIN · Configuration Supabase
-- À coller dans Supabase > SQL Editor > New query > Run
-- =====================================================

create extension if not exists pgcrypto;

-- 1) Table des signalements ---------------------------------------------
create table if not exists public.reports (
  id          uuid primary key default gen_random_uuid(),
  state       text not null check (state in ('power','outage','mixed')),
  lat         double precision not null check (lat between 3.90 and 4.25),   -- reste dans la zone de Douala
  lng         double precision not null check (lng between 9.55 and 9.95),
  accuracy    real not null check (accuracy >= 0 and accuracy <= 1000),      -- précision GPS max 1 km
  session_id  text not null check (char_length(session_id) between 16 and 64), -- identifiant anonyme, sans compte
  cell_lat    double precision generated always as (floor(lat / 0.01) * 0.01) stored, -- zone ≈ 1,1 km
  cell_lng    double precision generated always as (floor(lng / 0.01) * 0.01) stored,
  created_at  timestamptz not null default now()                              -- horodatage SERVEUR
);

create index if not exists reports_created_idx on public.reports (created_at desc);
create index if not exists reports_cell_idx    on public.reports (cell_lat, cell_lng, created_at desc);

-- 2) Sécurité : on peut ÉCRIRE un signalement, mais jamais LIRE les lignes brutes
alter table public.reports enable row level security;

drop policy if exists "insert_anonyme" on public.reports;
create policy "insert_anonyme" on public.reports
  for insert to anon, authenticated with check (true);   -- la validation est faite par les contraintes + le déclencheur
-- (aucune politique SELECT : les positions précises ne sont donc pas publiques)

-- 3) Anti-abus ------------------------------------------------------------
create or replace function public.check_report_limits()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  -- pas plus d'un signalement par minute et par session
  if exists (select 1 from reports
             where session_id = new.session_id and created_at > now() - interval '1 minute') then
    raise exception 'rate_limit';
  end if;
  -- pas plus de 20 signalements par heure et par session
  if (select count(*) from reports
      where session_id = new.session_id and created_at > now() - interval '1 hour') >= 20 then
    raise exception 'rate_limit_hour';
  end if;
  -- même état, même zone, même session : une seule fois par 10 minutes
  if exists (select 1 from reports
             where session_id = new.session_id and state = new.state
               and floor(lat / 0.01) = floor(new.lat / 0.01)
               and floor(lng / 0.01) = floor(new.lng / 0.01)
               and created_at > now() - interval '10 minutes') then
    raise exception 'duplicate';
  end if;
  return new;
end $$;

drop trigger if exists trg_check_report_limits on public.reports;
create trigger trg_check_report_limits
  before insert on public.reports
  for each row execute function public.check_report_limits();

-- 4) Agrégation par zone (seule lecture publique) ------------------------
-- Renvoie, par zone de ~1,1 km, un résumé des signalements récents.
-- Les signalements perdent de leur poids avec le temps (demi-vie ≈ 40 min).
create or replace function public.zone_summary(window_minutes int default 180)
returns table (
  cell_lat    double precision,
  cell_lng    double precision,
  n_reports   int,
  n_sessions  int,
  n_power     int,
  n_outage    int,
  n_mixed     int,
  w_power     double precision,
  w_outage    double precision,
  w_mixed     double precision,
  last_report timestamptz
)
language sql stable security definer set search_path = public as $$
  -- Règle : une session n'a qu'UNE information active par zone (la plus récente remplace les autres).
  with latest as (
    select distinct on (r.session_id, r.cell_lat, r.cell_lng)
           r.session_id, r.cell_lat, r.cell_lng, r.state, r.created_at
    from reports r
    where r.created_at > now() - make_interval(mins => window_minutes)
    order by r.session_id, r.cell_lat, r.cell_lng, r.created_at desc
  )
  select
    l.cell_lat, l.cell_lng,
    count(*)::int,
    count(distinct l.session_id)::int,
    (count(*) filter (where l.state = 'power'))::int,
    (count(*) filter (where l.state = 'outage'))::int,
    (count(*) filter (where l.state = 'mixed'))::int,
    coalesce(sum(exp(-extract(epoch from (now() - l.created_at)) / 3600.0)) filter (where l.state = 'power'),  0),
    coalesce(sum(exp(-extract(epoch from (now() - l.created_at)) / 3600.0)) filter (where l.state = 'outage'), 0),
    coalesce(sum(exp(-extract(epoch from (now() - l.created_at)) / 3600.0)) filter (where l.state = 'mixed'),  0),
    max(l.created_at)
  from latest l
  group by l.cell_lat, l.cell_lng
$$;

revoke all on function public.zone_summary(int) from public;
grant execute on function public.zone_summary(int) to anon, authenticated;

-- 4 bis) Autorisations d'accès via l'API (nécessaires sur les projets récents) ---
grant usage on schema public to anon, authenticated;
grant insert on public.reports to anon, authenticated;       -- écrire un signalement : oui
revoke select, update, delete on public.reports from anon, authenticated;  -- lire/modifier les lignes brutes : non
grant execute on function public.zone_summary(int) to anon, authenticated;

-- 5) Rétention (optionnel, plus tard) ------------------------------------
-- Supprimer les signalements de plus de 30 jours (à planifier avec pg_cron) :
-- delete from public.reports where created_at < now() - interval '30 days';
