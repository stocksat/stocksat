-- Descansos con aprobación: el técnico pide, el responsable aprueba (queda sellado).
-- Solo los descansos aprobados restan de la bolsa.
alter table public.horas_descansos
  add column if not exists estado        text not null default 'aprobado'
    check (estado in ('pendiente','aprobado')),
  add column if not exists solicitado_el timestamptz not null default now(),
  add column if not exists aprobado_por  text,
  add column if not exists aprobado_el   timestamptz;

-- Los descansos que ya existen los apuntó el responsable: quedan aprobados por él
update public.horas_descansos
   set aprobado_por = registrado_por, aprobado_el = created_at
 where estado = 'aprobado' and aprobado_el is null;

create or replace function public.horas_desc_trg() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    if not public.es_responsable() then
      new.estado := 'pendiente';
      new.registrado_por := coalesce(auth.jwt()->>'email','');
    end if;
    if new.estado = 'aprobado' then
      new.aprobado_por := coalesce(auth.jwt()->>'email','');
      new.aprobado_el := now();
    end if;
  elsif new.estado is distinct from old.estado then
    if new.estado = 'aprobado' then
      new.aprobado_por := coalesce(auth.jwt()->>'email','');
      new.aprobado_el := now();
    else
      new.aprobado_por := null; new.aprobado_el := null;
    end if;
  end if;
  return new;
end $$;

drop trigger if exists horas_desc_trg on public.horas_descansos;
create trigger horas_desc_trg before insert or update on public.horas_descansos
  for each row execute function public.horas_desc_trg();

drop policy if exists "hdesc_insert" on public.horas_descansos;
drop policy if exists "hdesc_update" on public.horas_descansos;
drop policy if exists "hdesc_delete" on public.horas_descansos;
create policy "hdesc_insert" on public.horas_descansos for insert to authenticated
  with check (public.es_responsable() or (user_id = (select auth.uid()) and estado = 'pendiente'));
create policy "hdesc_update" on public.horas_descansos for update to authenticated
  using (public.es_responsable()) with check (public.es_responsable());
create policy "hdesc_delete" on public.horas_descansos for delete to authenticated
  using (public.es_responsable() or (user_id = (select auth.uid()) and estado = 'pendiente'));
