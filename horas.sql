-- Stock Hoopo · Horas extra de guardia y bolsa de descanso
-- Pégalo en Supabase (proyecto Stock Hoopo) > SQL Editor > New query y pulsa Run.
-- Solo añade tablas y funciones nuevas: no toca el stock, las furgonetas ni los perfiles.
--
-- Regla (anexo operativo): minutos efectivos × 1,60 entre 09:00 y 21:00;
-- × 1,80 entre 21:00 y 24:00. La madrugada (00:00–09:00) queda como ajuste editable
-- por el responsable hasta que la empresa confirme su factor.

-- 1. ¿Quien llama es responsable? (se usa en las reglas de seguridad)
create or replace function public.es_responsable() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.perfiles where id = auth.uid() and rol = 'responsable');
$$;

-- 2. Ajustes: factores por franja (una sola fila)
create table if not exists public.horas_ajustes (
  id            int primary key default 1 check (id = 1),
  f_dia         numeric(4,2) not null default 1.60,   -- 09:00–21:00
  f_noche       numeric(4,2) not null default 1.80,   -- 21:00–24:00
  f_madrugada   numeric(4,2) not null default 1.80,   -- 00:00–09:00 (pendiente de confirmar)
  updated_at    timestamptz not null default now(),
  updated_by    text
);
insert into public.horas_ajustes (id) values (1) on conflict (id) do nothing;

-- 3. Intervenciones de guardia (las apunta cada técnico; las valida el responsable)
create table if not exists public.horas_intervenciones (
  id            uuid primary key default gen_random_uuid(),
  user_id       uuid not null default auth.uid() references auth.users(id) on delete cascade,
  email         text not null default coalesce(auth.jwt()->>'email',''),
  fecha         date not null,
  aviso         text not null default '',
  inicio        time not null,
  fin           time not null,
  nota          text not null default '',
  minutos       int  not null default 0,          -- minutos efectivos (calculado)
  min_dia       int  not null default 0,
  min_noche     int  not null default 0,
  min_madrugada int  not null default 0,
  f_dia         numeric(4,2) not null default 1.60,  -- factores usados (quedan fijos)
  f_noche       numeric(4,2) not null default 1.80,
  f_madrugada   numeric(4,2) not null default 1.80,
  min_bolsa     int  not null default 0,          -- minutos a bolsa (calculado)
  estado        text not null default 'pendiente' check (estado in ('pendiente','validada','rechazada')),
  validado_por  text,
  validado_el   timestamptz,
  motivo        text not null default '',
  created_at    timestamptz not null default now()
);
create index if not exists horas_int_user_fecha on public.horas_intervenciones (user_id, fecha desc);
create index if not exists horas_int_estado on public.horas_intervenciones (estado);

-- Calcula minutos por franja y minutos a bolsa en el servidor (nadie puede inventárselos),
-- y sella quién valida y cuándo.
create or replace function public.horas_int_calc() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  s int; d int; i int; m int; a public.horas_ajustes;
  cd int := 0; cn int := 0; cm int := 0;
begin
  -- Cambio de estado: solo el responsable, y queda sellado con su correo y la hora
  if tg_op = 'UPDATE' and new.estado is distinct from old.estado then
    if not public.es_responsable() then raise exception 'Solo el responsable puede validar o rechazar'; end if;
    if new.estado = 'pendiente' then new.validado_por := null; new.validado_el := null;
    else new.validado_por := coalesce(auth.jwt()->>'email',''); new.validado_el := now(); end if;
  elsif tg_op = 'UPDATE' and old.estado <> 'pendiente' and not public.es_responsable() then
    raise exception 'Una intervención validada o rechazada ya no se puede cambiar';
  end if;
  if tg_op = 'INSERT' then
    new.estado := 'pendiente'; new.validado_por := null; new.validado_el := null;
    if not public.es_responsable() then new.user_id := auth.uid(); new.email := coalesce(auth.jwt()->>'email',''); end if;
  end if;

  -- Recalcular solo si cambian las horas (o es nueva); los factores se fijan al apuntar
  if tg_op = 'INSERT' or new.inicio is distinct from old.inicio or new.fin is distinct from old.fin then
    select * into a from public.horas_ajustes where id = 1;
    s := extract(hour from new.inicio)::int * 60 + extract(minute from new.inicio)::int;
    d := (extract(hour from new.fin)::int * 60 + extract(minute from new.fin)::int) - s;
    if d <= 0 then d := d + 1440; end if;           -- pasa de medianoche
    for i in 0 .. d - 1 loop
      m := (s + i) % 1440;
      if m < 540 then cm := cm + 1;                 -- 00:00–09:00
      elsif m < 1260 then cd := cd + 1;             -- 09:00–21:00
      else cn := cn + 1; end if;                    -- 21:00–24:00
    end loop;
    new.minutos := d; new.min_dia := cd; new.min_noche := cn; new.min_madrugada := cm;
    new.f_dia := a.f_dia; new.f_noche := a.f_noche; new.f_madrugada := a.f_madrugada;
    new.min_bolsa := round(cd * a.f_dia + cn * a.f_noche + cm * a.f_madrugada);
  end if;
  return new;
end $$;

drop trigger if exists horas_int_calc on public.horas_intervenciones;
create trigger horas_int_calc before insert or update on public.horas_intervenciones
for each row execute function public.horas_int_calc();

-- 4. Descansos disfrutados (solo los apunta el responsable; quedan con fecha, hora y quién)
create table if not exists public.horas_descansos (
  id              uuid primary key default gen_random_uuid(),
  user_id         uuid not null references auth.users(id) on delete cascade,
  email           text not null default '',
  fecha           date not null,
  minutos         int  not null check (minutos > 0 and minutos <= 1440*31),
  nota            text not null default '',
  registrado_por  text not null default coalesce(auth.jwt()->>'email',''),
  created_at      timestamptz not null default now()
);
create index if not exists horas_desc_user_fecha on public.horas_descansos (user_id, fecha desc);

-- 5. Seguridad
alter table public.horas_ajustes enable row level security;
alter table public.horas_intervenciones enable row level security;
alter table public.horas_descansos enable row level security;

drop policy if exists "hajustes_select" on public.horas_ajustes;
drop policy if exists "hajustes_update" on public.horas_ajustes;
create policy "hajustes_select" on public.horas_ajustes for select to authenticated using (true);
create policy "hajustes_update" on public.horas_ajustes for update to authenticated using (public.es_responsable()) with check (public.es_responsable());

drop policy if exists "hint_select" on public.horas_intervenciones;
drop policy if exists "hint_insert" on public.horas_intervenciones;
drop policy if exists "hint_update" on public.horas_intervenciones;
drop policy if exists "hint_delete" on public.horas_intervenciones;
create policy "hint_select" on public.horas_intervenciones for select to authenticated
  using (user_id = (select auth.uid()) or public.es_responsable());
create policy "hint_insert" on public.horas_intervenciones for insert to authenticated
  with check (user_id = (select auth.uid()) or public.es_responsable());
create policy "hint_update" on public.horas_intervenciones for update to authenticated
  using ((user_id = (select auth.uid()) and estado = 'pendiente') or public.es_responsable())
  with check (user_id = (select auth.uid()) or public.es_responsable());
create policy "hint_delete" on public.horas_intervenciones for delete to authenticated
  using ((user_id = (select auth.uid()) and estado = 'pendiente') or public.es_responsable());

drop policy if exists "hdesc_select" on public.horas_descansos;
drop policy if exists "hdesc_insert" on public.horas_descansos;
drop policy if exists "hdesc_delete" on public.horas_descansos;
create policy "hdesc_select" on public.horas_descansos for select to authenticated
  using (user_id = (select auth.uid()) or public.es_responsable());
create policy "hdesc_insert" on public.horas_descansos for insert to authenticated
  with check (public.es_responsable());
create policy "hdesc_delete" on public.horas_descansos for delete to authenticated
  using (public.es_responsable());

-- 6. Lista de personas para el responsable (correo, etiqueta y rol de cada usuario con perfil)
create or replace function public.horas_personas()
returns table (id uuid, email text, etiqueta text, rol text)
language sql stable security definer set search_path = public as $$
  select p.id, u.email::text, coalesce(to_jsonb(p)->>'etiqueta','')::text, p.rol::text
  from public.perfiles p join auth.users u on u.id = p.id
  where public.es_responsable()
  order by u.email;
$$;
revoke all on function public.horas_personas() from public, anon;
grant execute on function public.horas_personas() to authenticated;
