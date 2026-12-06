-- ===== Ampliación 2026-12-06: histórico de observaciones (solo Alejandro) =====
create table if not exists public.obs_hist (
  id bigserial primary key,
  obs_id bigint not null,
  piso_id int,
  fecha date,                -- día de la limpieza a la que se puso
  texto text not null,
  quien text,                -- quien escribió la observación
  hecho_por text,            -- quien hizo este cambio
  accion text not null,      -- nueva | cambiada | borrada
  momento timestamptz not null default now()
);
create index if not exists obs_hist_piso_idx on public.obs_hist(piso_id, momento desc);
alter table public.obs_hist enable row level security;

-- quién está haciendo el cambio (lo fija cada función con set_config)
create or replace function public._obs_log() returns trigger
language plpgsql security definer set search_path = public as $$
declare p int; f date; q text; hp text := nullif(current_setting('sinese.quien', true), '');
begin
  if tg_op = 'DELETE' then
    select piso_id, fecha into p, f from obs_hist where obs_id = old.id order by id limit 1;
    select nombre into q from personas where id = old.persona_id;
    insert into obs_hist(obs_id, piso_id, fecha, texto, quien, hecho_por, accion)
      values (old.id, p, f, old.texto, q, coalesce(hp, 'se quitó la limpieza'), 'borrada');
    return old;
  end if;
  select piso_id, fecha into p, f from tareas where id = new.tarea_id;
  select nombre into q from personas where id = new.persona_id;
  if tg_op = 'INSERT' then
    insert into obs_hist(obs_id, piso_id, fecha, texto, quien, hecho_por, accion, momento)
      values (new.id, p, f, new.texto, q, q, 'nueva', new.creado);
  elsif new.texto is distinct from old.texto then
    insert into obs_hist(obs_id, piso_id, fecha, texto, quien, hecho_por, accion)
      values (new.id, p, f, new.texto, q, hp, 'cambiada');
  end if;
  return new;
end $$;
drop trigger if exists obs_log on public.incidencias;
create trigger obs_log after insert or update or delete on public.incidencias
  for each row execute function public._obs_log();

-- lo que ya estaba escrito entra en el histórico
insert into obs_hist(obs_id, piso_id, fecha, texto, quien, hecho_por, accion, momento)
select i.id, t.piso_id, t.fecha, i.texto, p.nombre, p.nombre, 'nueva', i.creado
from incidencias i join tareas t on t.id = i.tarea_id left join personas p on p.id = i.persona_id
where not exists (select 1 from obs_hist h where h.obs_id = i.id);

create or replace function public.editar_observacion(p_token uuid, p_id bigint, p_texto text) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas; o incidencias; x text;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  select * into o from incidencias where id = p_id;
  if not found then return json_build_object('error', 'Esa observación ya no existe'); end if;
  if o.persona_id is distinct from yo.id and yo.rol not in ('admin', 'encargada') then
    return json_build_object('error', 'Solo puede cambiarla quien la escribió o la encargada'); end if;
  perform set_config('sinese.quien', yo.nombre, true);
  x := btrim(coalesce(p_texto, ''));
  if length(x) = 0 then delete from incidencias where id = p_id; return json_build_object('ok', true, 'borrada', true); end if;
  if length(x) > 500 then return json_build_object('error', 'Máximo 500 letras'); end if;
  update incidencias set texto = x, editado = now() where id = p_id;
  return json_build_object('ok', true);
end $$;

create or replace function public.obs_historial(p_token uuid) returns json
language plpgsql stable security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  if not (yo.rol = 'admin' and yo.nombre = 'Alejandro') then return json_build_object('error', 'No tienes permiso'); end if;
  return json_build_object('ok', true, 'filas', (select coalesce(json_agg(json_build_object(
      'obs', h.obs_id, 'piso', coalesce(z.nombre, '?'), 'fecha', h.fecha, 'texto', h.texto, 'quien', h.quien,
      'por', h.hecho_por, 'accion', h.accion, 'momento', h.momento) order by h.momento desc, h.id desc), '[]'::json)
    from (select * from obs_hist order by momento desc, id desc limit 2000) h left join pisos z on z.id = h.piso_id));
end $$;
grant execute on function public.obs_historial(uuid) to anon;
notify pgrst, 'reload schema';
select 'ok' as resultado, (select count(*) from obs_hist) as en_historico;
