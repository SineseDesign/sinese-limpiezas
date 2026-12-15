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
