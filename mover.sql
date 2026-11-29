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
