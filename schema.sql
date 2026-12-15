-- Sinese Limpiezas · esquema y funciones (Supabase / Postgres)
-- Las tablas no son accesibles con la clave pública: todo pasa por funciones que comprueban la sesión.
create extension if not exists pgcrypto with schema extensions;

create table if not exists public.personas (
  id serial primary key,
  nombre text unique not null,
  rol text not null check (rol in ('admin','encargada','limpiadora')),
  pin_hash text,
  fallos int not null default 0,
  bloqueado_hasta timestamptz,
  activo boolean not null default true
);
create table if not exists public.sesiones (
  token uuid primary key default gen_random_uuid(),
  persona_id int not null references public.personas(id) on delete cascade,
  creado timestamptz not null default now()
);
create table if not exists public.pisos (
  id serial primary key,
  nombre text unique not null,
  amenitiz text,
  sale text,
  entra text,
  min_prev int,
  max_prev int,
  otra_zona boolean not null default false,
  activo boolean not null default true
);
create table if not exists public.tareas (
  id bigserial primary key,
  fecha date not null,
  piso_id int not null references public.pisos(id),
  pax int,                -- null = por confirmar, 0 = ese día no entra nadie
  limpiadora_id int references public.personas(id),
  entro timestamptz,
  salgo timestamptz,
  nueva boolean not null default false,
  prox_fecha date,
  prox_pax int,
  creado timestamptz not null default now()
);
create index if not exists tareas_fecha_idx on public.tareas(fecha);
create table if not exists public.incidencias (
  id bigserial primary key,
  tarea_id bigint not null references public.tareas(id) on delete cascade,
  persona_id int references public.personas(id),
  texto text not null,
  creado timestamptz not null default now()
);
create table if not exists public.vacaciones (
  id serial primary key,
  persona_id int not null references public.personas(id) on delete cascade,
  desde date not null,
  hasta date not null
);
alter table public.personas enable row level security;
alter table public.sesiones enable row level security;
alter table public.pisos enable row level security;
alter table public.tareas enable row level security;
alter table public.incidencias enable row level security;
alter table public.vacaciones enable row level security;

create or replace function public._quien(p_token uuid) returns public.personas
language sql stable security definer set search_path = public as $$
  select p.* from sesiones s join personas p on p.id = s.persona_id
  where s.token = p_token and p.activo limit 1
$$;

create or replace function public._gestiona(p_rol text, p_piso int) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(p_rol = 'admin'
    or (p_rol = 'encargada' and not coalesce((select otra_zona from pisos where id = p_piso), true)), false)
$$;

create or replace function public.lista_personas() returns json
language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(json_build_object('nombre', nombre, 'rol', rol, 'tiene_pin', pin_hash is not null)
    order by case rol when 'encargada' then 1 when 'limpiadora' then 2 else 3 end, nombre), '[]'::json)
  from personas where activo
$$;

create or replace function public.entrar(p_nombre text, p_pin text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare p personas; t uuid;
begin
  select * into p from personas where nombre = p_nombre and activo;
  if not found then return json_build_object('error', 'Persona no encontrada'); end if;
  if p_pin is null or p_pin !~ '^[0-9]{4,8}$' then
    return json_build_object('error', 'El PIN debe tener entre 4 y 8 cifras'); end if;
  if p.bloqueado_hasta is not null and p.bloqueado_hasta > now() then
    return json_build_object('error', 'Demasiados intentos. Espera cinco minutos.'); end if;
  if p.pin_hash is null then
    update personas set pin_hash = crypt(p_pin, gen_salt('bf')), fallos = 0, bloqueado_hasta = null where id = p.id;
  elsif p.pin_hash <> crypt(p_pin, p.pin_hash) then
    update personas set fallos = fallos + 1,
      bloqueado_hasta = case when fallos + 1 >= 5 then now() + interval '5 minutes' else null end
    where id = p.id;
    return json_build_object('error', 'PIN incorrecto');
  else
    update personas set fallos = 0, bloqueado_hasta = null where id = p.id;
  end if;
  insert into sesiones(persona_id) values (p.id) returning token into t;
  return json_build_object('token', t, 'id', p.id, 'nombre', p.nombre, 'rol', p.rol);
end $$;

create or replace function public.salir(p_token uuid) returns json
language sql security definer set search_path = public as $$
  delete from sesiones where token = p_token; select json_build_object('ok', true)
$$;

create or replace function public.datos(p_token uuid, p_desde date, p_hasta date) returns json
language plpgsql stable security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  return json_build_object(
    'yo', json_build_object('id', yo.id, 'nombre', yo.nombre, 'rol', yo.rol),
    'hoy', (now() at time zone 'Europe/Madrid')::date,
    'personas', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'rol', rol,
        'tiene_pin', pin_hash is not null) order by id), '[]'::json) from personas where activo),
    'pisos', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'sale', sale, 'entra', entra,
        'min', min_prev, 'max', max_prev, 'otra_zona', otra_zona) order by nombre), '[]'::json) from pisos where activo),
    'vacaciones', (select coalesce(json_agg(json_build_object('persona_id', persona_id, 'desde', desde, 'hasta', hasta)), '[]'::json)
        from vacaciones where hasta >= p_desde and desde <= p_hasta),
    'tareas', (select coalesce(json_agg(json_build_object('id', t.id, 'fecha', t.fecha, 'piso_id', t.piso_id, 'pax', t.pax,
        'limpiadora_id', t.limpiadora_id, 'entro', t.entro, 'salgo', t.salgo, 'nueva', t.nueva,
        'prox_fecha', t.prox_fecha, 'prox_pax', t.prox_pax,
        'inc', (select coalesce(json_agg(json_build_object('texto', i.texto, 'creado', i.creado,
            'quien', (select nombre from personas where id = i.persona_id)) order by i.creado), '[]'::json)
          from incidencias i where i.tarea_id = t.id)) order by t.fecha, t.id), '[]'::json)
      from tareas t join pisos z on z.id = t.piso_id
      where t.fecha between p_desde and p_hasta
        and (yo.rol = 'admin'
          or (yo.rol = 'encargada' and (not z.otra_zona or t.limpiadora_id = yo.id))
          or t.limpiadora_id = yo.id))
  );
end $$;

create or replace function public.editar_tarea(p_token uuid, p_tarea bigint, p_cambios jsonb) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas; t tareas; v int;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  select * into t from tareas where id = p_tarea;
  if not found then return json_build_object('error', 'Esa limpieza ya no existe'); end if;
  if not _gestiona(yo.rol, t.piso_id) then return json_build_object('error', 'No tienes permiso'); end if;
  if p_cambios ? 'limpiadora_id' then
    v := (p_cambios->>'limpiadora_id')::int;
    if v is not null and not exists (select 1 from personas where id = v and activo and rol in ('limpiadora','encargada')) then
      return json_build_object('error', 'Persona no válida'); end if;
    update tareas set limpiadora_id = v where id = p_tarea;
  end if;
  if p_cambios ? 'pax' then
    v := (p_cambios->>'pax')::int;
    if v is not null and (v < 0 or v > 30) then return json_build_object('error', 'Número de personas no válido'); end if;
    update tareas set pax = v where id = p_tarea;
  end if;
  if p_cambios ? 'fecha' then
    if t.entro is not null then return json_build_object('error', 'Esa limpieza ya está empezada'); end if;
    update tareas set fecha = (p_cambios->>'fecha')::date where id = p_tarea;
  end if;
  return json_build_object('ok', true);
end $$;

create or replace function public.nueva_tarea(p_token uuid, p_fecha date, p_piso int, p_pax int, p_limpiadora int) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas; n bigint;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  if not exists (select 1 from pisos where id = p_piso and activo) then return json_build_object('error', 'Piso no válido'); end if;
  if not _gestiona(yo.rol, p_piso) then return json_build_object('error', 'No tienes permiso'); end if;
  if p_pax is not null and (p_pax < 0 or p_pax > 30) then return json_build_object('error', 'Número de personas no válido'); end if;
  if p_limpiadora is not null and not exists (select 1 from personas where id = p_limpiadora and activo and rol in ('limpiadora','encargada')) then
    return json_build_object('error', 'Persona no válida'); end if;
  if exists (select 1 from tareas where fecha = p_fecha and piso_id = p_piso) then
    return json_build_object('error', 'Ese piso ya está en ese día'); end if;
  insert into tareas(fecha, piso_id, pax, limpiadora_id, nueva) values (p_fecha, p_piso, p_pax, p_limpiadora, true) returning id into n;
  return json_build_object('ok', true, 'id', n);
end $$;

create or replace function public.quitar_tarea(p_token uuid, p_tarea bigint) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas; t tareas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  select * into t from tareas where id = p_tarea;
  if not found then return json_build_object('ok', true); end if;
  if not _gestiona(yo.rol, t.piso_id) then return json_build_object('error', 'No tienes permiso'); end if;
  if t.entro is not null then return json_build_object('error', 'Esa limpieza ya está empezada'); end if;
  delete from tareas where id = p_tarea;
  return json_build_object('ok', true);
end $$;

create or replace function public.marcar(p_token uuid, p_tarea bigint, p_accion text) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas; t tareas; jefe boolean;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  select * into t from tareas where id = p_tarea;
  if not found then return json_build_object('error', 'Esa limpieza ya no existe'); end if;
  jefe := yo.rol in ('admin', 'encargada');
  if not jefe and t.limpiadora_id is distinct from yo.id then return json_build_object('error', 'Ese piso no es tuyo'); end if;
  if not jefe and t.fecha <> (now() at time zone 'Europe/Madrid')::date then
    return json_build_object('error', 'Solo se puede marcar el día de la limpieza'); end if;
  if p_accion = 'entro' then
    update tareas set entro = coalesce(entro, now()) where id = p_tarea;
  elsif p_accion = 'salgo' then
    if t.entro is null then return json_build_object('error', 'Primero marca la entrada'); end if;
    update tareas set salgo = coalesce(salgo, now()) where id = p_tarea;
  elsif p_accion = 'corregir' then
    update tareas set entro = null, salgo = null where id = p_tarea;
  else
    return json_build_object('error', 'Acción no válida');
  end if;
  return json_build_object('ok', true);
end $$;

create or replace function public.incidencia(p_token uuid, p_tarea bigint, p_texto text) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas; t tareas; x text;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  select * into t from tareas where id = p_tarea;
  if not found then return json_build_object('error', 'Esa limpieza ya no existe'); end if;
  if yo.rol = 'limpiadora' and t.limpiadora_id is distinct from yo.id then return json_build_object('error', 'Ese piso no es tuyo'); end if;
  x := btrim(coalesce(p_texto, ''));
  if length(x) = 0 or length(x) > 500 then return json_build_object('error', 'Escribe la incidencia (máximo 500 letras)'); end if;
  insert into incidencias(tarea_id, persona_id, texto) values (p_tarea, yo.id, x);
  return json_build_object('ok', true);
end $$;

create or replace function public.reset_pin(p_token uuid, p_persona int) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  if yo.rol <> 'admin' then return json_build_object('error', 'No tienes permiso'); end if;
  update personas set pin_hash = null, fallos = 0, bloqueado_hasta = null where id = p_persona;
  delete from sesiones where persona_id = p_persona;
  return json_build_object('ok', true);
end $$;

revoke execute on function public._quien(uuid) from public, anon, authenticated;
revoke execute on function public._gestiona(text, int) from public, anon, authenticated;
grant execute on function public.lista_personas() to anon;
grant execute on function public.entrar(text, text) to anon;
grant execute on function public.salir(uuid) to anon;
grant execute on function public.datos(uuid, date, date) to anon;
grant execute on function public.editar_tarea(uuid, bigint, jsonb) to anon;
grant execute on function public.nueva_tarea(uuid, date, int, int, int) to anon;
grant execute on function public.quitar_tarea(uuid, bigint) to anon;
grant execute on function public.marcar(uuid, bigint, text) to anon;
grant execute on function public.incidencia(uuid, bigint, text) to anon;
grant execute on function public.reset_pin(uuid, int) to anon;
notify pgrst, 'reload schema';

-- ===== Ampliación 2026-10-11: tiempo extra por piso y sincronización con Amenitiz =====
alter table public.pisos add column if not exists extra_min int not null default 0;
alter table public.tareas add column if not exists origen text not null default 'manual';
alter table public.tareas add column if not exists baja boolean not null default false;

create or replace function public.datos(p_token uuid, p_desde date, p_hasta date) returns json
language plpgsql stable security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  return json_build_object(
    'yo', json_build_object('id', yo.id, 'nombre', yo.nombre, 'rol', yo.rol),
    'hoy', (now() at time zone 'Europe/Madrid')::date,
    'personas', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'rol', rol,
        'tiene_pin', pin_hash is not null) order by id), '[]'::json) from personas where activo),
    'pisos', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'sale', sale, 'entra', entra,
        'min', min_prev, 'max', max_prev, 'otra_zona', otra_zona, 'extra', extra_min) order by nombre), '[]'::json) from pisos where activo),
    'vacaciones', (select coalesce(json_agg(json_build_object('persona_id', persona_id, 'desde', desde, 'hasta', hasta)), '[]'::json)
        from vacaciones where hasta >= p_desde and desde <= p_hasta),
    'tareas', (select coalesce(json_agg(json_build_object('id', t.id, 'fecha', t.fecha, 'piso_id', t.piso_id, 'pax', t.pax,
        'limpiadora_id', t.limpiadora_id, 'entro', t.entro, 'salgo', t.salgo, 'nueva', t.nueva,
        'prox_fecha', t.prox_fecha, 'prox_pax', t.prox_pax, 'baja', t.baja,
        'inc', (select coalesce(json_agg(json_build_object('texto', i.texto, 'creado', i.creado,
            'quien', (select nombre from personas where id = i.persona_id)) order by i.creado), '[]'::json)
          from incidencias i where i.tarea_id = t.id)) order by t.fecha, t.id), '[]'::json)
      from tareas t join pisos z on z.id = t.piso_id
      where t.fecha between p_desde and p_hasta
        and (yo.rol = 'admin'
          or (yo.rol = 'encargada' and (not z.otra_zona or t.limpiadora_id = yo.id))
          or t.limpiadora_id = yo.id))
  );
end $$;

-- Filas: [fecha, nombre en Amenitiz, personas que entran ese día (0 = nadie, null = sin dato), próxima entrada, personas de la próxima entrada]
create or replace function public.sincronizar(p_token uuid, p_desde date, p_hasta date, p_filas jsonb) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas; r jsonb; z int; t tareas; idn bigint; v_pax int; f date;
  hoy date := (now() at time zone 'Europe/Madrid')::date;
  n_new int := 0; n_upd int := 0; n_del int := 0; n_baja int := 0; n_ign int := 0; vistos bigint[] := '{}';
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  if yo.rol <> 'admin' then return json_build_object('error', 'No tienes permiso'); end if;
  if p_desde is null or p_hasta is null or p_hasta < p_desde or p_hasta - p_desde > 40
     or jsonb_typeof(p_filas) <> 'array' or jsonb_array_length(p_filas) = 0 then
    return json_build_object('error', 'Datos de Amenitiz vacíos o no válidos'); end if;
  for r in select * from jsonb_array_elements(p_filas) loop
    f := (r->>0)::date;
    if f < p_desde or f > p_hasta then continue; end if;
    select id into z from pisos where activo and lower(btrim(amenitiz)) = lower(btrim(r->>1));
    if z is null then n_ign := n_ign + 1; continue; end if;
    v_pax := (r->>2)::int;
    select * into t from tareas where fecha = f and piso_id = z;
    if found then
      vistos := vistos || t.id;
      if t.origen = 'amenitiz' and t.entro is null and (t.pax is distinct from v_pax
          or t.prox_fecha is distinct from (r->>3)::date or t.prox_pax is distinct from (r->>4)::int or t.baja) then
        update tareas set pax = v_pax, prox_fecha = (r->>3)::date, prox_pax = (r->>4)::int, baja = false where id = t.id;
        n_upd := n_upd + 1;
      elsif t.baja then
        update tareas set baja = false where id = t.id;
      end if;
    else
      insert into tareas(fecha, piso_id, pax, prox_fecha, prox_pax, origen, nueva)
        values (f, z, v_pax, (r->>3)::date, (r->>4)::int, 'amenitiz', f - hoy <= 8) returning id into idn;
      vistos := vistos || idn; n_new := n_new + 1;
    end if;
  end loop;
  delete from tareas where origen = 'amenitiz' and fecha between greatest(p_desde, hoy) and p_hasta
    and entro is null and limpiadora_id is null and not (id = any(vistos));
  get diagnostics n_del = row_count;
  update tareas set baja = true where origen = 'amenitiz' and fecha between greatest(p_desde, hoy) and p_hasta
    and entro is null and limpiadora_id is not null and not baja and not (id = any(vistos));
  get diagnostics n_baja = row_count;
  return json_build_object('ok', true, 'nuevas', n_new, 'actualizadas', n_upd, 'quitadas', n_del, 'bajas', n_baja, 'ignoradas', n_ign);
end $$;
grant execute on function public.sincronizar(uuid, date, date, jsonb) to anon;
notify pgrst, 'reload schema';
-- ===== Ampliación 2026-11-17: avisos a las limpiadoras de cambios en sus pisos =====
create table if not exists public.avisos (
  id bigserial primary key,
  persona_id int not null references public.personas(id) on delete cascade,
  tarea_id bigint,
  tipo text not null,           -- nuevo | quitado | cambio
  texto text not null,
  creado timestamptz not null default now(),
  visto boolean not null default false
);
create index if not exists avisos_persona_idx on public.avisos(persona_id) where not visto;
alter table public.avisos enable row level security;

create or replace function public._fecha_txt(f date) returns text language sql immutable as $$
  select (array['domingo','lunes','martes','miércoles','jueves','viernes','sábado'])[extract(dow from f)::int+1] || ' ' || extract(day from f)::int
$$;

create or replace function public._avisar_tarea() returns trigger
language plpgsql security definer set search_path = public as $$
declare n text; hoy date := (now() at time zone 'Europe/Madrid')::date;
begin
  if tg_op = 'DELETE' then
    if old.limpiadora_id is not null and old.salgo is null and old.fecha >= hoy then
      select nombre into n from pisos where id = old.piso_id;
      insert into avisos(persona_id, tarea_id, tipo, texto) values (old.limpiadora_id, null, 'quitado', 'Se ha quitado ' || n || ' del ' || _fecha_txt(old.fecha) || '.');
    end if;
    return old;
  end if;
  select nombre into n from pisos where id = new.piso_id;
  if tg_op = 'INSERT' then
    if new.limpiadora_id is not null and new.fecha >= hoy then
      insert into avisos(persona_id, tarea_id, tipo, texto) values (new.limpiadora_id, new.id, 'nuevo', 'Nuevo piso: ' || n || ' el ' || _fecha_txt(new.fecha) || '.');
    end if;
    return new;
  end if;
  if new.limpiadora_id is distinct from old.limpiadora_id then
    if old.limpiadora_id is not null and old.fecha >= hoy and old.salgo is null then
      insert into avisos(persona_id, tarea_id, tipo, texto) values (old.limpiadora_id, null, 'quitado', 'Ya no tienes ' || n || ' el ' || _fecha_txt(old.fecha) || '.');
    end if;
    if new.limpiadora_id is not null and new.fecha >= hoy then
      insert into avisos(persona_id, tarea_id, tipo, texto) values (new.limpiadora_id, new.id, 'nuevo', 'Nuevo piso: ' || n || ' el ' || _fecha_txt(new.fecha) || '.');
    end if;
  elsif new.fecha is distinct from old.fecha and new.limpiadora_id is not null and new.fecha >= hoy then
    insert into avisos(persona_id, tarea_id, tipo, texto) values (new.limpiadora_id, new.id, 'cambio', n || ' cambia del ' || _fecha_txt(old.fecha) || ' al ' || _fecha_txt(new.fecha) || '.');
  end if;
  return new;
end $$;
drop trigger if exists tareas_avisos on public.tareas;
create trigger tareas_avisos after insert or update of limpiadora_id, fecha or delete on public.tareas
  for each row execute function public._avisar_tarea();

create or replace function public.mis_avisos(p_token uuid) returns json
language plpgsql stable security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  return (select coalesce(json_agg(json_build_object('id', id, 'tarea_id', tarea_id, 'tipo', tipo, 'texto', texto, 'creado', creado) order by creado), '[]'::json)
    from avisos where persona_id = yo.id and not visto);
end $$;

create or replace function public.avisos_vistos(p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  update avisos set visto = true where persona_id = yo.id and not visto;
  return json_build_object('ok', true);
end $$;
revoke execute on function public._avisar_tarea() from public, anon, authenticated;
grant execute on function public.mis_avisos(uuid) to anon;
grant execute on function public.avisos_vistos(uuid) to anon;
notify pgrst, 'reload schema';
-- ===== Ampliación 2026-11-17: trabajos internos (almacén) =====
alter table public.pisos add column if not exists interno boolean not null default false;
insert into public.pisos(nombre, amenitiz, otra_zona, extra_min, interno) values ('Almacén', null, false, 0, true) on conflict (nombre) do nothing;
update public.pisos set interno = true, extra_min = 0, zona = null where nombre = 'Almacén';

create or replace function public.datos(p_token uuid, p_desde date, p_hasta date) returns json
language plpgsql stable security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  return json_build_object(
    'yo', json_build_object('id', yo.id, 'nombre', yo.nombre, 'rol', yo.rol),
    'hoy', (now() at time zone 'Europe/Madrid')::date,
    'personas', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'rol', rol,
        'tiene_pin', pin_hash is not null) order by id), '[]'::json) from personas where activo),
    'pisos', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'sale', sale, 'entra', entra,
        'min', min_prev, 'max', max_prev, 'otra_zona', otra_zona, 'extra', extra_min, 'zona', zona, 'interno', interno) order by nombre), '[]'::json) from pisos where activo),
    'vacaciones', (select coalesce(json_agg(json_build_object('persona_id', persona_id, 'desde', desde, 'hasta', hasta)), '[]'::json)
        from vacaciones where hasta >= p_desde and desde <= p_hasta),
    'tareas', (select coalesce(json_agg(json_build_object('id', t.id, 'fecha', t.fecha, 'piso_id', t.piso_id, 'pax', t.pax,
        'limpiadora_id', t.limpiadora_id, 'entro', t.entro, 'salgo', t.salgo, 'nueva', t.nueva,
        'prox_fecha', t.prox_fecha, 'prox_pax', t.prox_pax, 'baja', t.baja,
        'inc', (select coalesce(json_agg(json_build_object('texto', i.texto, 'creado', i.creado,
            'quien', (select nombre from personas where id = i.persona_id)) order by i.creado), '[]'::json)
          from incidencias i where i.tarea_id = t.id)) order by t.fecha, t.id), '[]'::json)
      from tareas t join pisos z on z.id = t.piso_id
      where t.fecha between p_desde and p_hasta
        and (yo.rol = 'admin'
          or (yo.rol = 'encargada' and (not z.otra_zona or t.limpiadora_id = yo.id))
          or t.limpiadora_id = yo.id))
  );
end $$;

create or replace function public.nueva_tarea(p_token uuid, p_fecha date, p_piso int, p_pax int, p_limpiadora int) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas; n bigint; es_int boolean;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  select interno into es_int from pisos where id = p_piso and activo;
  if not found then return json_build_object('error', 'Piso no válido'); end if;
  if not _gestiona(yo.rol, p_piso) then return json_build_object('error', 'No tienes permiso'); end if;
  if p_pax is not null and (p_pax < 0 or p_pax > 30) then return json_build_object('error', 'Número de personas no válido'); end if;
  if p_limpiadora is not null and not exists (select 1 from personas where id = p_limpiadora and activo and rol in ('limpiadora','encargada')) then
    return json_build_object('error', 'Persona no válida'); end if;
  if es_int then
    if exists (select 1 from tareas where fecha = p_fecha and piso_id = p_piso and limpiadora_id is not distinct from p_limpiadora and salgo is null) then
      return json_build_object('error', 'Ya tienes un trabajo sin terminar hoy'); end if;
  elsif exists (select 1 from tareas where fecha = p_fecha and piso_id = p_piso) then
    return json_build_object('error', 'Ese piso ya está en ese día'); end if;
  insert into tareas(fecha, piso_id, pax, limpiadora_id, nueva) values (p_fecha, p_piso, p_pax, p_limpiadora, not es_int) returning id into n;
  return json_build_object('ok', true, 'id', n);
end $$;
grant execute on function public.nueva_tarea(uuid, date, int, int, int) to anon;

create or replace function public._avisar_tarea() returns trigger
language plpgsql security definer set search_path = public as $$
declare n text; ii boolean; hoy date := (now() at time zone 'Europe/Madrid')::date;
begin
  if tg_op = 'DELETE' then select interno into ii from pisos where id = old.piso_id; else select interno into ii from pisos where id = new.piso_id; end if;
  if coalesce(ii, false) then if tg_op = 'DELETE' then return old; end if; return new; end if;
  if tg_op = 'DELETE' then
    if old.limpiadora_id is not null and old.salgo is null and old.fecha >= hoy then
      select nombre into n from pisos where id = old.piso_id;
      insert into avisos(persona_id, tarea_id, tipo, texto) values (old.limpiadora_id, null, 'quitado', 'Se ha quitado ' || n || ' del ' || _fecha_txt(old.fecha) || '.');
    end if;
    return old;
  end if;
  select nombre into n from pisos where id = new.piso_id;
  if tg_op = 'INSERT' then
    if new.limpiadora_id is not null and new.fecha >= hoy then
      insert into avisos(persona_id, tarea_id, tipo, texto) values (new.limpiadora_id, new.id, 'nuevo', 'Nuevo piso: ' || n || ' el ' || _fecha_txt(new.fecha) || '.');
    end if;
    return new;
  end if;
  if new.limpiadora_id is distinct from old.limpiadora_id then
    if old.limpiadora_id is not null and old.fecha >= hoy and old.salgo is null then
      insert into avisos(persona_id, tarea_id, tipo, texto) values (old.limpiadora_id, null, 'quitado', 'Ya no tienes ' || n || ' el ' || _fecha_txt(old.fecha) || '.');
    end if;
    if new.limpiadora_id is not null and new.fecha >= hoy then
      insert into avisos(persona_id, tarea_id, tipo, texto) values (new.limpiadora_id, new.id, 'nuevo', 'Nuevo piso: ' || n || ' el ' || _fecha_txt(new.fecha) || '.');
    end if;
  elsif new.fecha is distinct from old.fecha and new.limpiadora_id is not null and new.fecha >= hoy then
    insert into avisos(persona_id, tarea_id, tipo, texto) values (new.limpiadora_id, new.id, 'cambio', n || ' cambia del ' || _fecha_txt(old.fecha) || ' al ' || _fecha_txt(new.fecha) || '.');
  end if;
  return new;
end $$;
notify pgrst, 'reload schema';
-- ===== Ampliación 2026-11-22: pisos limpiados por empresas externas =====
alter table public.pisos add column if not exists externo boolean not null default false;
insert into public.pisos(nombre, amenitiz, otra_zona, extra_min, externo) values
 ('Almuñécar','ALMUÑECAR',true,0,true),('Benalmádena','BENALMADENA FIRMAMENTO',true,0,true),('Roquetas','ROQUETAS',true,0,true),
 ('Carihuela Park','CARIHUELA PARK 909',true,0,true),('La Roca A','LA ROCA -A',true,0,true),('Roca 602-B','ROCA 602-B',true,0,true),
 ('Torremolinos Close','TORREMOLINOS',true,0,true)
 on conflict (nombre) do update set amenitiz = excluded.amenitiz, otra_zona = true, externo = true, activo = true;

create or replace function public.datos(p_token uuid, p_desde date, p_hasta date) returns json
language plpgsql stable security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  return json_build_object(
    'yo', json_build_object('id', yo.id, 'nombre', yo.nombre, 'rol', yo.rol),
    'hoy', (now() at time zone 'Europe/Madrid')::date,
    'personas', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'rol', rol,
        'tiene_pin', pin_hash is not null) order by id), '[]'::json) from personas where activo),
    'pisos', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'sale', sale, 'entra', entra,
        'min', min_prev, 'max', max_prev, 'otra_zona', otra_zona, 'extra', extra_min, 'zona', zona, 'interno', interno, 'externo', externo) order by nombre), '[]'::json) from pisos where activo),
    'vacaciones', (select coalesce(json_agg(json_build_object('persona_id', persona_id, 'desde', desde, 'hasta', hasta)), '[]'::json)
        from vacaciones where hasta >= p_desde and desde <= p_hasta),
    'tareas', (select coalesce(json_agg(json_build_object('id', t.id, 'fecha', t.fecha, 'piso_id', t.piso_id, 'pax', t.pax,
        'limpiadora_id', t.limpiadora_id, 'entro', t.entro, 'salgo', t.salgo, 'nueva', t.nueva,
        'prox_fecha', t.prox_fecha, 'prox_pax', t.prox_pax, 'baja', t.baja,
        'inc', (select coalesce(json_agg(json_build_object('texto', i.texto, 'creado', i.creado,
            'quien', (select nombre from personas where id = i.persona_id)) order by i.creado), '[]'::json)
          from incidencias i where i.tarea_id = t.id)) order by t.fecha, t.id), '[]'::json)
      from tareas t join pisos z on z.id = t.piso_id
      where t.fecha between p_desde and p_hasta
        and (yo.rol = 'admin'
          or (yo.rol = 'encargada' and (not z.otra_zona or t.limpiadora_id = yo.id))
          or t.limpiadora_id = yo.id))
  );
end $$;

create or replace function public.marcar(p_token uuid, p_tarea bigint, p_accion text) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas; t tareas; jefe boolean;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  select * into t from tareas where id = p_tarea;
  if not found then return json_build_object('error', 'Esa limpieza ya no existe'); end if;
  jefe := yo.rol in ('admin', 'encargada');
  if p_accion = 'hecho' then
    if yo.rol <> 'admin' then return json_build_object('error', 'No tienes permiso'); end if;
    update tareas set entro = coalesce(entro, now()), salgo = coalesce(salgo, now()) where id = p_tarea;
    return json_build_object('ok', true);
  end if;
  if not jefe and t.limpiadora_id is distinct from yo.id then return json_build_object('error', 'Ese piso no es tuyo'); end if;
  if not jefe and t.fecha <> (now() at time zone 'Europe/Madrid')::date then
    return json_build_object('error', 'Solo se puede marcar el día de la limpieza'); end if;
  if p_accion = 'entro' then
    update tareas set entro = coalesce(entro, now()) where id = p_tarea;
  elsif p_accion = 'salgo' then
    if t.entro is null then return json_build_object('error', 'Primero marca la entrada'); end if;
    update tareas set salgo = coalesce(salgo, now()) where id = p_tarea;
  elsif p_accion = 'corregir' then
    update tareas set entro = null, salgo = null where id = p_tarea;
  else
    return json_build_object('error', 'Acción no válida');
  end if;
  return json_build_object('ok', true);
end $$;
notify pgrst, 'reload schema';
select string_agg(nombre || ' = ' || amenitiz, ', ' order by nombre) externos from public.pisos where externo;
-- ===== Ampliación 2026-11-23: personas que entran, automáticas desde Amenitiz =====
create or replace function public.datos(p_token uuid, p_desde date, p_hasta date) returns json
language plpgsql stable security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  return json_build_object(
    'yo', json_build_object('id', yo.id, 'nombre', yo.nombre, 'rol', yo.rol),
    'hoy', (now() at time zone 'Europe/Madrid')::date,
    'personas', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'rol', rol,
        'tiene_pin', pin_hash is not null) order by id), '[]'::json) from personas where activo),
    'pisos', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'sale', sale, 'entra', entra,
        'min', min_prev, 'max', max_prev, 'otra_zona', otra_zona, 'extra', extra_min, 'zona', zona, 'interno', interno, 'externo', externo) order by nombre), '[]'::json) from pisos where activo),
    'vacaciones', (select coalesce(json_agg(json_build_object('persona_id', persona_id, 'desde', desde, 'hasta', hasta)), '[]'::json)
        from vacaciones where hasta >= p_desde and desde <= p_hasta),
    'tareas', (select coalesce(json_agg(json_build_object('id', t.id, 'fecha', t.fecha, 'piso_id', t.piso_id, 'pax', t.pax,
        'limpiadora_id', t.limpiadora_id, 'entro', t.entro, 'salgo', t.salgo, 'nueva', t.nueva,
        'prox_fecha', t.prox_fecha, 'prox_pax', t.prox_pax, 'baja', t.baja, 'origen', t.origen,
        'inc', (select coalesce(json_agg(json_build_object('texto', i.texto, 'creado', i.creado,
            'quien', (select nombre from personas where id = i.persona_id)) order by i.creado), '[]'::json)
          from incidencias i where i.tarea_id = t.id)) order by t.fecha, t.id), '[]'::json)
      from tareas t join pisos z on z.id = t.piso_id
      where t.fecha between p_desde and p_hasta
        and (yo.rol = 'admin'
          or (yo.rol = 'encargada' and (not z.otra_zona or t.limpiadora_id = yo.id))
          or t.limpiadora_id = yo.id))
  );
end $$;

create or replace function public.sincronizar(p_token uuid, p_desde date, p_hasta date, p_filas jsonb) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas; r jsonb; z int; t tareas; idn bigint; v_pax int; f date;
  hoy date := (now() at time zone 'Europe/Madrid')::date;
  n_new int := 0; n_upd int := 0; n_del int := 0; n_baja int := 0; n_ign int := 0; vistos bigint[] := '{}';
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  if yo.rol <> 'admin' then return json_build_object('error', 'No tienes permiso'); end if;
  if p_desde is null or p_hasta is null or p_hasta < p_desde or p_hasta - p_desde > 40
     or jsonb_typeof(p_filas) <> 'array' or jsonb_array_length(p_filas) = 0 then
    return json_build_object('error', 'Datos de Amenitiz vacíos o no válidos'); end if;
  for r in select * from jsonb_array_elements(p_filas) loop
    f := (r->>0)::date;
    if f < p_desde or f > p_hasta then continue; end if;
    select id into z from pisos where activo and lower(btrim(amenitiz)) = lower(btrim(r->>1));
    if z is null then n_ign := n_ign + 1; continue; end if;
    v_pax := (r->>2)::int;
    select * into t from tareas where fecha = f and piso_id = z;
    if found then
      vistos := vistos || t.id;
      if t.entro is null and (t.origen is distinct from 'amenitiz' or t.pax is distinct from v_pax
          or t.prox_fecha is distinct from (r->>3)::date or t.prox_pax is distinct from (r->>4)::int or t.baja) then
        update tareas set pax = v_pax, prox_fecha = (r->>3)::date, prox_pax = (r->>4)::int, baja = false, origen = 'amenitiz' where id = t.id;
        n_upd := n_upd + 1;
      elsif t.baja then
        update tareas set baja = false where id = t.id;
      end if;
    else
      insert into tareas(fecha, piso_id, pax, prox_fecha, prox_pax, origen, nueva)
        values (f, z, v_pax, (r->>3)::date, (r->>4)::int, 'amenitiz', f - hoy <= 8) returning id into idn;
      vistos := vistos || idn; n_new := n_new + 1;
    end if;
  end loop;
  delete from tareas where origen = 'amenitiz' and fecha between greatest(p_desde, hoy) and p_hasta
    and entro is null and limpiadora_id is null and not (id = any(vistos));
  get diagnostics n_del = row_count;
  update tareas set baja = true where origen = 'amenitiz' and fecha between greatest(p_desde, hoy) and p_hasta
    and entro is null and limpiadora_id is not null and not baja and not (id = any(vistos));
  get diagnostics n_baja = row_count;
  return json_build_object('ok', true, 'nuevas', n_new, 'actualizadas', n_upd, 'quitadas', n_del, 'bajas', n_baja, 'ignoradas', n_ign);
end $$;
notify pgrst, 'reload schema';
-- ===== Ampliación 2026-11-29: pasar una limpieza a otro día y observaciones para todos =====
alter table public.tareas add column if not exists movida_de date;  -- fecha original de Amenitiz si se ha cambiado de día

create or replace function public.editar_tarea(p_token uuid, p_tarea bigint, p_cambios jsonb) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas; t tareas; v int; nf date; hoy date := (now() at time zone 'Europe/Madrid')::date;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  select * into t from tareas where id = p_tarea;
  if not found then return json_build_object('error', 'Esa limpieza ya no existe'); end if;
  if not _gestiona(yo.rol, t.piso_id) then return json_build_object('error', 'No tienes permiso'); end if;
  if p_cambios ? 'fecha' then
    nf := (p_cambios->>'fecha')::date;
    if t.entro is not null then return json_build_object('error', 'Esa limpieza ya está empezada'); end if;
    if nf is null or nf < hoy or nf > hoy + 60 then return json_build_object('error', 'Fecha no válida'); end if;
    if exists (select 1 from tareas where piso_id = t.piso_id and fecha = nf and id <> t.id) then
      return json_build_object('error', 'Ese piso ya tiene una limpieza ese día'); end if;
    update tareas set fecha = nf,
      movida_de = case when t.origen = 'amenitiz' then nullif(coalesce(t.movida_de, t.fecha), nf) else null end
      where id = p_tarea;
  end if;
  if p_cambios ? 'limpiadora_id' then
    v := (p_cambios->>'limpiadora_id')::int;
    if v is not null and not exists (select 1 from personas where id = v and activo and rol in ('limpiadora','encargada')) then
      return json_build_object('error', 'Persona no válida'); end if;
    update tareas set limpiadora_id = v where id = p_tarea;
  end if;
  if p_cambios ? 'pax' then
    v := (p_cambios->>'pax')::int;
    if v is not null and (v < 0 or v > 30) then return json_build_object('error', 'Número de personas no válido'); end if;
    update tareas set pax = v where id = p_tarea;
  end if;
  return json_build_object('ok', true);
end $$;

create or replace function public.incidencia(p_token uuid, p_tarea bigint, p_texto text) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas; t tareas; x text;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  select * into t from tareas where id = p_tarea;
  if not found then return json_build_object('error', 'Esa limpieza ya no existe'); end if;
  if yo.rol = 'limpiadora' and t.limpiadora_id is distinct from yo.id then return json_build_object('error', 'Ese piso no es tuyo'); end if;
  x := btrim(coalesce(p_texto, ''));
  if length(x) = 0 or length(x) > 500 then return json_build_object('error', 'Escribe la observación (máximo 500 letras)'); end if;
  insert into incidencias(tarea_id, persona_id, texto) values (p_tarea, yo.id, x);
  return json_build_object('ok', true);
end $$;

create or replace function public.sincronizar(p_token uuid, p_desde date, p_hasta date, p_filas jsonb) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas; r jsonb; z int; t tareas; idn bigint; v_pax int; f date;
  hoy date := (now() at time zone 'Europe/Madrid')::date;
  n_new int := 0; n_upd int := 0; n_del int := 0; n_baja int := 0; n_ign int := 0; vistos bigint[] := '{}';
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  if yo.rol <> 'admin' then return json_build_object('error', 'No tienes permiso'); end if;
  if p_desde is null or p_hasta is null or p_hasta < p_desde or p_hasta - p_desde > 40
     or jsonb_typeof(p_filas) <> 'array' or jsonb_array_length(p_filas) = 0 then
    return json_build_object('error', 'Datos de Amenitiz vacíos o no válidos'); end if;
  for r in select * from jsonb_array_elements(p_filas) loop
    f := (r->>0)::date;
    if f < p_desde or f > p_hasta then continue; end if;
    select id into z from pisos where activo and lower(btrim(amenitiz)) = lower(btrim(r->>1));
    if z is null then n_ign := n_ign + 1; continue; end if;
    v_pax := (r->>2)::int;
    select * into t from tareas where piso_id = z and (fecha = f or movida_de = f) order by (fecha = f) desc limit 1;
    if found then
      vistos := vistos || t.id;
      if t.entro is null and (t.origen is distinct from 'amenitiz' or t.pax is distinct from v_pax
          or t.prox_fecha is distinct from (r->>3)::date or t.prox_pax is distinct from (r->>4)::int or t.baja) then
        update tareas set pax = v_pax, prox_fecha = (r->>3)::date, prox_pax = (r->>4)::int, baja = false, origen = 'amenitiz' where id = t.id;
        n_upd := n_upd + 1;
      elsif t.baja then
        update tareas set baja = false where id = t.id;
      end if;
    else
      insert into tareas(fecha, piso_id, pax, prox_fecha, prox_pax, origen, nueva)
        values (f, z, v_pax, (r->>3)::date, (r->>4)::int, 'amenitiz', f - hoy <= 8) returning id into idn;
      vistos := vistos || idn; n_new := n_new + 1;
    end if;
  end loop;
  delete from tareas where origen = 'amenitiz' and fecha between greatest(p_desde, hoy) and p_hasta
    and entro is null and limpiadora_id is null and movida_de is null and not (id = any(vistos));
  get diagnostics n_del = row_count;
  update tareas set baja = true where origen = 'amenitiz' and fecha between greatest(p_desde, hoy) and p_hasta
    and entro is null and limpiadora_id is not null and not baja and movida_de is null and not (id = any(vistos));
  get diagnostics n_baja = row_count;
  return json_build_object('ok', true, 'nuevas', n_new, 'actualizadas', n_upd, 'quitadas', n_del, 'bajas', n_baja, 'ignoradas', n_ign);
end $$;
create or replace function public.datos(p_token uuid, p_desde date, p_hasta date) returns json
language plpgsql stable security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  return json_build_object(
    'yo', json_build_object('id', yo.id, 'nombre', yo.nombre, 'rol', yo.rol),
    'hoy', (now() at time zone 'Europe/Madrid')::date,
    'personas', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'rol', rol,
        'tiene_pin', pin_hash is not null) order by id), '[]'::json) from personas where activo),
    'pisos', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'sale', sale, 'entra', entra,
        'min', min_prev, 'max', max_prev, 'otra_zona', otra_zona, 'extra', extra_min, 'zona', zona, 'interno', interno, 'externo', externo) order by nombre), '[]'::json) from pisos where activo),
    'vacaciones', (select coalesce(json_agg(json_build_object('persona_id', persona_id, 'desde', desde, 'hasta', hasta)), '[]'::json)
        from vacaciones where hasta >= p_desde and desde <= p_hasta),
    'tareas', (select coalesce(json_agg(json_build_object('id', t.id, 'fecha', t.fecha, 'piso_id', t.piso_id, 'pax', t.pax,
        'limpiadora_id', t.limpiadora_id, 'entro', t.entro, 'salgo', t.salgo, 'nueva', t.nueva,
        'prox_fecha', t.prox_fecha, 'prox_pax', t.prox_pax, 'baja', t.baja, 'origen', t.origen, 'movida_de', t.movida_de,
        'inc', (select coalesce(json_agg(json_build_object('texto', i.texto, 'creado', i.creado,
            'quien', (select nombre from personas where id = i.persona_id)) order by i.creado), '[]'::json)
          from incidencias i where i.tarea_id = t.id)) order by t.fecha, t.id), '[]'::json)
      from tareas t join pisos z on z.id = t.piso_id
      where t.fecha between p_desde and p_hasta
        and (yo.rol = 'admin'
          or (yo.rol = 'encargada' and (not z.otra_zona or t.limpiadora_id = yo.id))
          or t.limpiadora_id = yo.id))
  );
end $$;

notify pgrst, 'reload schema';
select 'ok' as resultado;
-- ===== Ampliación 2026-12-06: observaciones editables =====
alter table public.incidencias add column if not exists editado timestamptz;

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
  x := btrim(coalesce(p_texto, ''));
  if length(x) = 0 then delete from incidencias where id = p_id; return json_build_object('ok', true, 'borrada', true); end if;
  if length(x) > 500 then return json_build_object('error', 'Máximo 500 letras'); end if;
  update incidencias set texto = x, editado = now() where id = p_id;
  return json_build_object('ok', true);
end $$;
grant execute on function public.editar_observacion(uuid, bigint, text) to anon;

create or replace function public.datos(p_token uuid, p_desde date, p_hasta date) returns json
language plpgsql stable security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  return json_build_object(
    'yo', json_build_object('id', yo.id, 'nombre', yo.nombre, 'rol', yo.rol),
    'hoy', (now() at time zone 'Europe/Madrid')::date,
    'personas', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'rol', rol,
        'tiene_pin', pin_hash is not null) order by id), '[]'::json) from personas where activo),
    'pisos', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'sale', sale, 'entra', entra,
        'min', min_prev, 'max', max_prev, 'otra_zona', otra_zona, 'extra', extra_min, 'zona', zona, 'interno', interno, 'externo', externo) order by nombre), '[]'::json) from pisos where activo),
    'vacaciones', (select coalesce(json_agg(json_build_object('persona_id', persona_id, 'desde', desde, 'hasta', hasta)), '[]'::json)
        from vacaciones where hasta >= p_desde and desde <= p_hasta),
    'tareas', (select coalesce(json_agg(json_build_object('id', t.id, 'fecha', t.fecha, 'piso_id', t.piso_id, 'pax', t.pax,
        'limpiadora_id', t.limpiadora_id, 'entro', t.entro, 'salgo', t.salgo, 'nueva', t.nueva,
        'prox_fecha', t.prox_fecha, 'prox_pax', t.prox_pax, 'baja', t.baja, 'origen', t.origen, 'movida_de', t.movida_de,
        'inc', (select coalesce(json_agg(json_build_object('id', i.id, 'pid', i.persona_id, 'editado', i.editado, 'texto', i.texto, 'creado', i.creado,
            'quien', (select nombre from personas where id = i.persona_id)) order by i.creado), '[]'::json)
          from incidencias i where i.tarea_id = t.id)) order by t.fecha, t.id), '[]'::json)
      from tareas t join pisos z on z.id = t.piso_id
      where t.fecha between p_desde and p_hasta
        and (yo.rol = 'admin'
          or (yo.rol = 'encargada' and (not z.otra_zona or t.limpiadora_id = yo.id))
          or t.limpiadora_id = yo.id))
  );
end $$;

notify pgrst, 'reload schema';
select 'ok' as resultado;
-- ===== Ampliación 2026-12-06: reservas a dos meses vista; las limpiezas con observaciones no se borran solas =====
create or replace function public.sincronizar(p_token uuid, p_desde date, p_hasta date, p_filas jsonb) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas; r jsonb; z int; t tareas; idn bigint; v_pax int; f date;
  hoy date := (now() at time zone 'Europe/Madrid')::date;
  n_new int := 0; n_upd int := 0; n_del int := 0; n_baja int := 0; n_ign int := 0; vistos bigint[] := '{}';
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  if yo.rol <> 'admin' then return json_build_object('error', 'No tienes permiso'); end if;
  if p_desde is null or p_hasta is null or p_hasta < p_desde or p_hasta - p_desde > 100
     or jsonb_typeof(p_filas) <> 'array' or jsonb_array_length(p_filas) = 0 then
    return json_build_object('error', 'Datos de Amenitiz vacíos o no válidos'); end if;
  for r in select * from jsonb_array_elements(p_filas) loop
    f := (r->>0)::date;
    if f < p_desde or f > p_hasta then continue; end if;
    select id into z from pisos where activo and lower(btrim(amenitiz)) = lower(btrim(r->>1));
    if z is null then n_ign := n_ign + 1; continue; end if;
    v_pax := (r->>2)::int;
    select * into t from tareas where piso_id = z and (fecha = f or movida_de = f) order by (fecha = f) desc limit 1;
    if found then
      vistos := vistos || t.id;
      if t.entro is null and (t.origen is distinct from 'amenitiz' or t.pax is distinct from v_pax
          or t.prox_fecha is distinct from (r->>3)::date or t.prox_pax is distinct from (r->>4)::int or t.baja) then
        update tareas set pax = v_pax, prox_fecha = (r->>3)::date, prox_pax = (r->>4)::int, baja = false, origen = 'amenitiz' where id = t.id;
        n_upd := n_upd + 1;
      elsif t.baja then
        update tareas set baja = false where id = t.id;
      end if;
    else
      insert into tareas(fecha, piso_id, pax, prox_fecha, prox_pax, origen, nueva)
        values (f, z, v_pax, (r->>3)::date, (r->>4)::int, 'amenitiz', f - hoy <= 8) returning id into idn;
      vistos := vistos || idn; n_new := n_new + 1;
    end if;
  end loop;
  delete from tareas where origen = 'amenitiz' and fecha between greatest(p_desde, hoy) and p_hasta
    and entro is null and limpiadora_id is null and movida_de is null and not (id = any(vistos))
    and not exists (select 1 from incidencias i where i.tarea_id = tareas.id);
  get diagnostics n_del = row_count;
  update tareas set baja = true where origen = 'amenitiz' and fecha between greatest(p_desde, hoy) and p_hasta
    and entro is null and not baja and movida_de is null and not (id = any(vistos))
    and (limpiadora_id is not null or exists (select 1 from incidencias i where i.tarea_id = tareas.id));
  get diagnostics n_baja = row_count;
  return json_build_object('ok', true, 'nuevas', n_new, 'actualizadas', n_upd, 'quitadas', n_del, 'bajas', n_baja, 'ignoradas', n_ign);
end $$;
notify pgrst, 'reload schema';
select 'ok' as resultado;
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
-- ===== Ampliación 2026-12-06: Alejandro marca observaciones como solucionadas o las borra de su histórico =====
create table if not exists public.obs_resueltas (
  obs_id bigint primary key,
  momento timestamptz not null default now()
);
alter table public.obs_resueltas enable row level security;

create or replace function public.obs_resolver(p_token uuid, p_obs bigint, p_accion text) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  if not (yo.rol = 'admin' and yo.nombre = 'Alejandro') then return json_build_object('error', 'No tienes permiso'); end if;
  if p_accion = 'resolver' then
    insert into obs_resueltas(obs_id) values (p_obs) on conflict (obs_id) do nothing;
  elsif p_accion = 'reabrir' then
    delete from obs_resueltas where obs_id = p_obs;
  elsif p_accion = 'borrar' then
    delete from obs_hist where obs_id = p_obs;
    delete from obs_resueltas where obs_id = p_obs;
  else
    return json_build_object('error', 'Acción no válida');
  end if;
  return json_build_object('ok', true);
end $$;
grant execute on function public.obs_resolver(uuid, bigint, text) to anon;

create or replace function public.obs_historial(p_token uuid) returns json
language plpgsql stable security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  if not (yo.rol = 'admin' and yo.nombre = 'Alejandro') then return json_build_object('error', 'No tienes permiso'); end if;
  return json_build_object('ok', true, 'filas', (select coalesce(json_agg(json_build_object(
      'obs', h.obs_id, 'piso', coalesce(z.nombre, '?'), 'fecha', h.fecha, 'texto', h.texto, 'quien', h.quien,
      'por', h.hecho_por, 'accion', h.accion, 'momento', h.momento,
      'resuelta', (select r.momento from obs_resueltas r where r.obs_id = h.obs_id)) order by h.momento desc, h.id desc), '[]'::json)
    from (select * from obs_hist order by momento desc, id desc limit 3000) h left join pisos z on z.id = h.piso_id));
end $$;
notify pgrst, 'reload schema';
select 'ok' as resultado;
-- ===== Ampliación 2026-12-09: entradas sin salida previa en el periodo (piso vacío antes de la llegada) =====
alter table public.tareas add column if not exists solo_entrada boolean not null default false;

create or replace function public.datos(p_token uuid, p_desde date, p_hasta date) returns json
language plpgsql stable security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  return json_build_object(
    'yo', json_build_object('id', yo.id, 'nombre', yo.nombre, 'rol', yo.rol),
    'hoy', (now() at time zone 'Europe/Madrid')::date,
    'personas', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'rol', rol,
        'tiene_pin', pin_hash is not null) order by id), '[]'::json) from personas where activo),
    'pisos', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'sale', sale, 'entra', entra,
        'min', min_prev, 'max', max_prev, 'otra_zona', otra_zona, 'extra', extra_min, 'zona', zona, 'interno', interno, 'externo', externo) order by nombre), '[]'::json) from pisos where activo),
    'vacaciones', (select coalesce(json_agg(json_build_object('persona_id', persona_id, 'desde', desde, 'hasta', hasta)), '[]'::json)
        from vacaciones where hasta >= p_desde and desde <= p_hasta),
    'tareas', (select coalesce(json_agg(json_build_object('id', t.id, 'fecha', t.fecha, 'piso_id', t.piso_id, 'pax', t.pax,
        'limpiadora_id', t.limpiadora_id, 'entro', t.entro, 'salgo', t.salgo, 'nueva', t.nueva,
        'prox_fecha', t.prox_fecha, 'prox_pax', t.prox_pax, 'baja', t.baja, 'origen', t.origen, 'movida_de', t.movida_de, 'solo_entrada', t.solo_entrada,
        'inc', (select coalesce(json_agg(json_build_object('id', i.id, 'pid', i.persona_id, 'editado', i.editado, 'texto', i.texto, 'creado', i.creado,
            'quien', (select nombre from personas where id = i.persona_id)) order by i.creado), '[]'::json)
          from incidencias i where i.tarea_id = t.id)) order by t.fecha, t.id), '[]'::json)
      from tareas t join pisos z on z.id = t.piso_id
      where t.fecha between p_desde and p_hasta
        and (yo.rol = 'admin'
          or (yo.rol = 'encargada' and (not z.otra_zona or t.limpiadora_id = yo.id))
          or t.limpiadora_id = yo.id))
  );
end $$;


create or replace function public.sincronizar(p_token uuid, p_desde date, p_hasta date, p_filas jsonb) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas; r jsonb; z int; t tareas; idn bigint; v_pax int; f date; v_se boolean;
  hoy date := (now() at time zone 'Europe/Madrid')::date;
  n_new int := 0; n_upd int := 0; n_del int := 0; n_baja int := 0; n_ign int := 0; vistos bigint[] := '{}';
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  if yo.rol <> 'admin' then return json_build_object('error', 'No tienes permiso'); end if;
  if p_desde is null or p_hasta is null or p_hasta < p_desde or p_hasta - p_desde > 100
     or jsonb_typeof(p_filas) <> 'array' or jsonb_array_length(p_filas) = 0 then
    return json_build_object('error', 'Datos de Amenitiz vacíos o no válidos'); end if;
  for r in select * from jsonb_array_elements(p_filas) loop
    f := (r->>0)::date;
    if f < p_desde or f > p_hasta then continue; end if;
    select id into z from pisos where activo and lower(btrim(amenitiz)) = lower(btrim(r->>1));
    if z is null then n_ign := n_ign + 1; continue; end if;
    v_pax := (r->>2)::int;
    v_se := coalesce((r->>5)::int, 0) = 1;
    select * into t from tareas where piso_id = z and (fecha = f or movida_de = f) order by (fecha = f) desc limit 1;
    if found then
      vistos := vistos || t.id;
      if t.entro is null and (t.origen is distinct from 'amenitiz' or t.pax is distinct from v_pax
          or t.prox_fecha is distinct from (r->>3)::date or t.prox_pax is distinct from (r->>4)::int or t.baja or t.solo_entrada is distinct from v_se) then
        update tareas set pax = v_pax, prox_fecha = (r->>3)::date, prox_pax = (r->>4)::int, baja = false, origen = 'amenitiz', solo_entrada = v_se where id = t.id;
        n_upd := n_upd + 1;
      elsif t.baja then
        update tareas set baja = false where id = t.id;
      end if;
    else
      insert into tareas(fecha, piso_id, pax, prox_fecha, prox_pax, origen, nueva, solo_entrada)
        values (f, z, v_pax, (r->>3)::date, (r->>4)::int, 'amenitiz', f - hoy <= 8, v_se) returning id into idn;
      vistos := vistos || idn; n_new := n_new + 1;
    end if;
  end loop;
  delete from tareas where origen = 'amenitiz' and fecha between greatest(p_desde, hoy) and p_hasta
    and entro is null and limpiadora_id is null and movida_de is null and not (id = any(vistos))
    and not exists (select 1 from incidencias i where i.tarea_id = tareas.id);
  get diagnostics n_del = row_count;
  update tareas set baja = true where origen = 'amenitiz' and fecha between greatest(p_desde, hoy) and p_hasta
    and entro is null and not baja and movida_de is null and not (id = any(vistos))
    and (limpiadora_id is not null or exists (select 1 from incidencias i where i.tarea_id = tareas.id));
  get diagnostics n_baja = row_count;
  return json_build_object('ok', true, 'nuevas', n_new, 'actualizadas', n_upd, 'quitadas', n_del, 'bajas', n_baja, 'ignoradas', n_ign);
end $$;
notify pgrst, 'reload schema';
select 'ok' as resultado;
-- ===== Ampliación 2026-12-15: el histórico de observaciones lo ven también Javi y Nuria (administración); horas 11:00-15:00 en los pisos que no tenían =====
update pisos set sale = coalesce(sale, '11:00'), entra = coalesce(entra, '15:00') where activo and not interno and (sale is null or entra is null);

create or replace function public.obs_resolver(p_token uuid, p_obs bigint, p_accion text) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  if yo.rol <> 'admin' then return json_build_object('error', 'No tienes permiso'); end if;
  if p_accion = 'resolver' then
    insert into obs_resueltas(obs_id) values (p_obs) on conflict (obs_id) do nothing;
  elsif p_accion = 'reabrir' then
    delete from obs_resueltas where obs_id = p_obs;
  elsif p_accion = 'borrar' then
    delete from obs_hist where obs_id = p_obs;
    delete from obs_resueltas where obs_id = p_obs;
  else
    return json_build_object('error', 'Acción no válida');
  end if;
  return json_build_object('ok', true);
end $$;

create or replace function public.obs_historial(p_token uuid) returns json
language plpgsql stable security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  if yo.rol <> 'admin' then return json_build_object('error', 'No tienes permiso'); end if;
  return json_build_object('ok', true, 'filas', (select coalesce(json_agg(json_build_object(
      'obs', h.obs_id, 'piso', coalesce(z.nombre, '?'), 'fecha', h.fecha, 'texto', h.texto, 'quien', h.quien,
      'por', h.hecho_por, 'accion', h.accion, 'momento', h.momento,
      'resuelta', (select r.momento from obs_resueltas r where r.obs_id = h.obs_id)) order by h.momento desc, h.id desc), '[]'::json)
    from (select * from obs_hist order by momento desc, id desc limit 3000) h left join pisos z on z.id = h.piso_id));
end $$;
notify pgrst, 'reload schema';
select 'ok' as resultado, (select count(*) from pisos where activo and not interno and (sale is null or entra is null)) as sin_horas;
-- ===== Ampliación 2026-12-15: niños en las reservas (de Amenitiz) =====
alter table public.tareas add column if not exists ninos int;       -- niños de la reserva que entra ese día
alter table public.tareas add column if not exists prox_ninos int;  -- niños de la próxima reserva

create or replace function public.datos(p_token uuid, p_desde date, p_hasta date) returns json
language plpgsql stable security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  return json_build_object(
    'yo', json_build_object('id', yo.id, 'nombre', yo.nombre, 'rol', yo.rol),
    'hoy', (now() at time zone 'Europe/Madrid')::date,
    'personas', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'rol', rol,
        'tiene_pin', pin_hash is not null) order by id), '[]'::json) from personas where activo),
    'pisos', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'sale', sale, 'entra', entra,
        'min', min_prev, 'max', max_prev, 'otra_zona', otra_zona, 'extra', extra_min, 'zona', zona, 'interno', interno, 'externo', externo) order by nombre), '[]'::json) from pisos where activo),
    'vacaciones', (select coalesce(json_agg(json_build_object('persona_id', persona_id, 'desde', desde, 'hasta', hasta)), '[]'::json)
        from vacaciones where hasta >= p_desde and desde <= p_hasta),
    'tareas', (select coalesce(json_agg(json_build_object('id', t.id, 'fecha', t.fecha, 'piso_id', t.piso_id, 'pax', t.pax,
        'limpiadora_id', t.limpiadora_id, 'entro', t.entro, 'salgo', t.salgo, 'nueva', t.nueva,
        'prox_fecha', t.prox_fecha, 'prox_pax', t.prox_pax, 'baja', t.baja, 'origen', t.origen, 'movida_de', t.movida_de, 'solo_entrada', t.solo_entrada, 'ninos', t.ninos, 'prox_ninos', t.prox_ninos,
        'inc', (select coalesce(json_agg(json_build_object('id', i.id, 'pid', i.persona_id, 'editado', i.editado, 'texto', i.texto, 'creado', i.creado,
            'quien', (select nombre from personas where id = i.persona_id)) order by i.creado), '[]'::json)
          from incidencias i where i.tarea_id = t.id)) order by t.fecha, t.id), '[]'::json)
      from tareas t join pisos z on z.id = t.piso_id
      where t.fecha between p_desde and p_hasta
        and (yo.rol = 'admin'
          or (yo.rol = 'encargada' and (not z.otra_zona or t.limpiadora_id = yo.id))
          or t.limpiadora_id = yo.id))
  );
end $$;



create or replace function public.sincronizar(p_token uuid, p_desde date, p_hasta date, p_filas jsonb) returns json
language plpgsql security definer set search_path = public as $$
declare yo personas; r jsonb; z int; t tareas; idn bigint; v_pax int; f date; v_se boolean;
  hoy date := (now() at time zone 'Europe/Madrid')::date;
  n_new int := 0; n_upd int := 0; n_del int := 0; n_baja int := 0; n_ign int := 0; vistos bigint[] := '{}';
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  if yo.rol <> 'admin' then return json_build_object('error', 'No tienes permiso'); end if;
  if p_desde is null or p_hasta is null or p_hasta < p_desde or p_hasta - p_desde > 100
     or jsonb_typeof(p_filas) <> 'array' or jsonb_array_length(p_filas) = 0 then
    return json_build_object('error', 'Datos de Amenitiz vacíos o no válidos'); end if;
  for r in select * from jsonb_array_elements(p_filas) loop
    f := (r->>0)::date;
    if f < p_desde or f > p_hasta then continue; end if;
    select id into z from pisos where activo and lower(btrim(amenitiz)) = lower(btrim(r->>1));
    if z is null then n_ign := n_ign + 1; continue; end if;
    v_pax := (r->>2)::int;
    v_se := coalesce((r->>5)::int, 0) = 1;
    select * into t from tareas where piso_id = z and (fecha = f or movida_de = f) order by (fecha = f) desc limit 1;
    if found then
      vistos := vistos || t.id;
      if t.entro is null and (t.origen is distinct from 'amenitiz' or t.pax is distinct from v_pax
          or t.prox_fecha is distinct from (r->>3)::date or t.prox_pax is distinct from (r->>4)::int or t.baja or t.solo_entrada is distinct from v_se
          or t.ninos is distinct from (r->>6)::int or t.prox_ninos is distinct from (r->>7)::int) then
        update tareas set pax = v_pax, prox_fecha = (r->>3)::date, prox_pax = (r->>4)::int, baja = false, origen = 'amenitiz', solo_entrada = v_se, ninos = (r->>6)::int, prox_ninos = (r->>7)::int where id = t.id;
        n_upd := n_upd + 1;
      elsif t.baja then
        update tareas set baja = false where id = t.id;
      end if;
    else
      insert into tareas(fecha, piso_id, pax, prox_fecha, prox_pax, origen, nueva, solo_entrada, ninos, prox_ninos)
        values (f, z, v_pax, (r->>3)::date, (r->>4)::int, 'amenitiz', f - hoy <= 8, v_se, (r->>6)::int, (r->>7)::int) returning id into idn;
      vistos := vistos || idn; n_new := n_new + 1;
    end if;
  end loop;
  delete from tareas where origen = 'amenitiz' and fecha between greatest(p_desde, hoy) and p_hasta
    and entro is null and limpiadora_id is null and movida_de is null and not (id = any(vistos))
    and not exists (select 1 from incidencias i where i.tarea_id = tareas.id);
  get diagnostics n_del = row_count;
  update tareas set baja = true where origen = 'amenitiz' and fecha between greatest(p_desde, hoy) and p_hasta
    and entro is null and not baja and movida_de is null and not (id = any(vistos))
    and (limpiadora_id is not null or exists (select 1 from incidencias i where i.tarea_id = tareas.id));
  get diagnostics n_baja = row_count;
  return json_build_object('ok', true, 'nuevas', n_new, 'actualizadas', n_upd, 'quitadas', n_del, 'bajas', n_baja, 'ignoradas', n_ign);
end $$;
notify pgrst, 'reload schema';
select 'ok' as resultado;
-- ===== Ampliación 2026-12-15: gasolina por desplazamiento (Villa Cártama 4 €) =====
alter table public.pisos add column if not exists gasolina numeric(6,2) not null default 0;
update public.pisos set gasolina = 4 where amenitiz = 'VILLA CARTAMA';

create or replace function public.datos(p_token uuid, p_desde date, p_hasta date) returns json
language plpgsql stable security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  return json_build_object(
    'yo', json_build_object('id', yo.id, 'nombre', yo.nombre, 'rol', yo.rol),
    'hoy', (now() at time zone 'Europe/Madrid')::date,
    'personas', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'rol', rol,
        'tiene_pin', pin_hash is not null) order by id), '[]'::json) from personas where activo),
    'pisos', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'sale', sale, 'entra', entra,
        'min', min_prev, 'max', max_prev, 'otra_zona', otra_zona, 'extra', extra_min, 'zona', zona, 'interno', interno, 'externo', externo, 'gasolina', gasolina) order by nombre), '[]'::json) from pisos where activo),
    'vacaciones', (select coalesce(json_agg(json_build_object('persona_id', persona_id, 'desde', desde, 'hasta', hasta)), '[]'::json)
        from vacaciones where hasta >= p_desde and desde <= p_hasta),
    'tareas', (select coalesce(json_agg(json_build_object('id', t.id, 'fecha', t.fecha, 'piso_id', t.piso_id, 'pax', t.pax,
        'limpiadora_id', t.limpiadora_id, 'entro', t.entro, 'salgo', t.salgo, 'nueva', t.nueva,
        'prox_fecha', t.prox_fecha, 'prox_pax', t.prox_pax, 'baja', t.baja, 'origen', t.origen, 'movida_de', t.movida_de, 'solo_entrada', t.solo_entrada, 'ninos', t.ninos, 'prox_ninos', t.prox_ninos,
        'inc', (select coalesce(json_agg(json_build_object('id', i.id, 'pid', i.persona_id, 'editado', i.editado, 'texto', i.texto, 'creado', i.creado,
            'quien', (select nombre from personas where id = i.persona_id)) order by i.creado), '[]'::json)
          from incidencias i where i.tarea_id = t.id)) order by t.fecha, t.id), '[]'::json)
      from tareas t join pisos z on z.id = t.piso_id
      where t.fecha between p_desde and p_hasta
        and (yo.rol = 'admin'
          or (yo.rol = 'encargada' and (not z.otra_zona or t.limpiadora_id = yo.id))
          or t.limpiadora_id = yo.id))
  );
end $$;



notify pgrst, 'reload schema';
select nombre||' gasolina '||gasolina as r from pisos where gasolina > 0;
-- ===== Ampliación 2026-12-15: el tiempo previsto de limpieza solo lo recibe administración =====
create or replace function public.datos(p_token uuid, p_desde date, p_hasta date) returns json
language plpgsql stable security definer set search_path = public as $$
declare yo personas;
begin
  select * into yo from _quien(p_token);
  if yo.id is null then return json_build_object('error', 'sesion'); end if;
  return json_build_object(
    'yo', json_build_object('id', yo.id, 'nombre', yo.nombre, 'rol', yo.rol),
    'hoy', (now() at time zone 'Europe/Madrid')::date,
    'personas', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'rol', rol,
        'tiene_pin', pin_hash is not null) order by id), '[]'::json) from personas where activo),
    'pisos', (select coalesce(json_agg(json_build_object('id', id, 'nombre', nombre, 'sale', sale, 'entra', entra,
        'min', case when yo.rol = 'admin' then min_prev end, 'max', case when yo.rol = 'admin' then max_prev end, 'otra_zona', otra_zona, 'extra', extra_min, 'zona', zona, 'interno', interno, 'externo', externo, 'gasolina', gasolina) order by nombre), '[]'::json) from pisos where activo),
    'vacaciones', (select coalesce(json_agg(json_build_object('persona_id', persona_id, 'desde', desde, 'hasta', hasta)), '[]'::json)
        from vacaciones where hasta >= p_desde and desde <= p_hasta),
    'tareas', (select coalesce(json_agg(json_build_object('id', t.id, 'fecha', t.fecha, 'piso_id', t.piso_id, 'pax', t.pax,
        'limpiadora_id', t.limpiadora_id, 'entro', t.entro, 'salgo', t.salgo, 'nueva', t.nueva,
        'prox_fecha', t.prox_fecha, 'prox_pax', t.prox_pax, 'baja', t.baja, 'origen', t.origen, 'movida_de', t.movida_de, 'solo_entrada', t.solo_entrada, 'ninos', t.ninos, 'prox_ninos', t.prox_ninos,
        'inc', (select coalesce(json_agg(json_build_object('id', i.id, 'pid', i.persona_id, 'editado', i.editado, 'texto', i.texto, 'creado', i.creado,
            'quien', (select nombre from personas where id = i.persona_id)) order by i.creado), '[]'::json)
          from incidencias i where i.tarea_id = t.id)) order by t.fecha, t.id), '[]'::json)
      from tareas t join pisos z on z.id = t.piso_id
      where t.fecha between p_desde and p_hasta
        and (yo.rol = 'admin'
          or (yo.rol = 'encargada' and (not z.otra_zona or t.limpiadora_id = yo.id))
          or t.limpiadora_id = yo.id))
  );
end $$;



notify pgrst, 'reload schema';
select 'ok' as resultado;
