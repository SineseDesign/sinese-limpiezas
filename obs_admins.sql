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
