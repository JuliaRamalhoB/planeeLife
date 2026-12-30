-- 1) O amigo convidado ganha 3 dias (antes 14) e os dias de todos ficam guardados, sem prazo, até haver plano pago.
-- 2) A pessoa pode apagar a própria conta.

alter table public.rewards add column motivo text not null default 'convidou' check (motivo in ('convidou','convidado'));
alter table public.rewards drop constraint rewards_invite_id_key;
alter table public.rewards add constraint rewards_convite_pessoa unique (invite_id, user_id);
create index rewards_user on public.rewards (user_id);
create index profiles_invited_by on public.profiles (invited_by);
alter table public.profiles drop column trial_until; -- nunca chegou a ser usada

-- Se uma das pessoas apagar a conta, a outra não perde os dias que já ganhou.
alter table public.rewards alter column invite_id drop not null;
alter table public.rewards drop constraint rewards_invite_id_fkey;
alter table public.rewards add constraint rewards_invite_id_fkey foreign key (invite_id) references public.invites(id) on delete set null;
alter table public.invites drop constraint invites_inviter_fkey;
alter table public.invites add constraint invites_inviter_fkey foreign key (inviter) references auth.users(id) on delete set null;

create or replace function public.aceitar_convite(codigo text)
returns text language plpgsql security definer set search_path = '' as $$
declare
  eu uuid := auth.uid();
  quem uuid;
  ano int := extract(year from (now() at time zone 'Europe/Lisbon'))::int;
  nasceu timestamptz;
  conv bigint;
begin
  if eu is null then return 'sem_login'; end if;
  -- "for update": dois amigos ao mesmo tempo não passam do limite de 3.
  select user_id into quem from public.profiles where invite_code = lower(trim(codigo)) for update;
  if quem is null then return 'codigo_invalido'; end if;
  if quem = eu then return 'proprio_convite'; end if;
  if exists (select 1 from public.invites where invitee = eu) then return 'ja_convidado'; end if;
  select created_at into nasceu from auth.users where id = eu;
  if nasceu < now() - interval '7 days' then return 'conta_antiga'; end if;
  if (select count(*) from public.invites where inviter = quem and year = ano) >= 3 then return 'limite_do_amigo'; end if;
  insert into public.invites (inviter, invitee, year) values (quem, eu, ano) returning id into conv;
  insert into public.rewards (user_id, invite_id, days, year, motivo) values (eu, conv, 3, ano, 'convidado');
  update public.profiles set invited_by = quem where user_id = eu;
  return 'ok';
end $$;

create or replace function public.marcar_dia()
returns void language plpgsql security definer set search_path = '' as $$
declare
  eu uuid := auth.uid();
  hoje date := (now() at time zone 'Europe/Lisbon')::date;
  c record;
  ganho int;
begin
  if eu is null then return; end if;
  insert into public.activity_days (user_id, day) values (eu, hoje) on conflict do nothing;
  select * into c from public.invites where invitee = eu and rewarded_at is null and inviter is not null for update;
  if not found then return; end if;
  if (select count(*) from public.activity_days where user_id = eu and day >= (c.created_at at time zone 'Europe/Lisbon')::date) < 3 then return; end if;
  -- o máximo de 21 dias por ano só conta os dias ganhos a convidar
  select coalesce(sum(days),0) into ganho from public.rewards where user_id = c.inviter and year = c.year and motivo = 'convidou';
  update public.invites set rewarded_at = now() where id = c.id;
  if ganho + 7 <= 21 then
    insert into public.rewards (user_id, invite_id, days, year, motivo) values (c.inviter, c.id, 7, c.year, 'convidou');
  end if;
end $$;

create or replace function public.meu_estado()
returns json language sql stable security definer set search_path = '' as $$
  select json_build_object(
    'codigo', p.invite_code,
    'convites_ano', (select count(*) from public.invites i where i.inviter = p.user_id and i.year = extract(year from (now() at time zone 'Europe/Lisbon'))::int),
    'convites_ativos', (select count(*) from public.invites i where i.inviter = p.user_id and i.rewarded_at is not null),
    'dias_guardados', (select coalesce(sum(r.days),0) from public.rewards r where r.user_id = p.user_id)
  ) from public.profiles p where p.user_id = auth.uid()
$$;

-- Depois de apagada a conta, um login ainda aberto noutro aparelho não pode enviar fotos (sem perfil = limite cheio).
create or replace function public.fotos_contagem()
returns int language sql stable security definer set search_path = '' as $$
  select case when exists (select 1 from public.profiles where user_id = auth.uid())
    then (select count(*)::int from storage.objects where bucket_id = 'fotos' and owner_id = auth.uid()::text)
    else 1000 end
$$;

-- Apaga a conta de quem chama e, em cascata, itens, perfil, dias e prémios.
-- As fotos têm de sair primeiro pela API de ficheiros (o site trata disso); se restar alguma, não apaga.
create or replace function public.apagar_conta()
returns text language plpgsql security definer set search_path = '' as $$
declare eu uuid := auth.uid();
begin
  if eu is null then return 'sem_login'; end if;
  if exists (select 1 from storage.objects where bucket_id = 'fotos' and (storage.foldername(name))[1] = eu::text) then return 'tem_fotos'; end if;
  delete from auth.users where id = eu;
  return 'ok';
end $$;
revoke execute on function public.apagar_conta() from public, anon;
grant  execute on function public.apagar_conta() to authenticated;
