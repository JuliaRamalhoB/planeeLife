-- Etapa 1: contas, sincronização e convites (planee)
-- Regra de ouro: cada pessoa só lê e escreve o que é dela (RLS).
-- Convites, dias de uso e prémios só mudam por funções do servidor.

------------------------------------------------------------
-- 1. Itens (objetivos, lançamentos, diário, livros...)
------------------------------------------------------------
create table public.items (
  user_id    uuid        not null default auth.uid() references auth.users(id) on delete cascade,
  id         text        not null check (char_length(id) between 1 and 80),
  kind       text        not null check (char_length(kind) between 1 and 20),
  data       jsonb       not null,
  deleted    boolean     not null default false,
  updated_at timestamptz not null default now(),
  primary key (user_id, id),
  constraint item_tamanho check (octet_length(data::text) <= 200000)
);
create index items_user_updated on public.items (user_id, updated_at);

alter table public.items enable row level security;
create policy "itens: ler os meus"     on public.items for select to authenticated using (user_id = (select auth.uid()));
create policy "itens: criar os meus"   on public.items for insert to authenticated with check (user_id = (select auth.uid()));
create policy "itens: mudar os meus"   on public.items for update to authenticated using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy "itens: apagar os meus"  on public.items for delete to authenticated using (user_id = (select auth.uid()));

-- Hora do servidor em cada escrita (para puxar só o que mudou) e
-- "vale a alteração mais recente": se a cópia guardada for mais nova (_m), mantém-na.
create or replace function public.items_antes_de_gravar()
returns trigger language plpgsql set search_path = '' as $$
begin
  if tg_op = 'UPDATE' and coalesce(old.data->>'_m','') > coalesce(new.data->>'_m','') then
    return old;
  end if;
  new.updated_at := now();
  return new;
end $$;
create trigger items_antes_de_gravar before insert or update on public.items
  for each row execute function public.items_antes_de_gravar();

------------------------------------------------------------
-- 2. Perfis e convites
------------------------------------------------------------
create table public.profiles (
  user_id     uuid primary key references auth.users(id) on delete cascade,
  invite_code text not null unique default substr(replace(gen_random_uuid()::text,'-',''),1,8),
  invited_by  uuid references auth.users(id) on delete set null,
  trial_until timestamptz,
  created_at  timestamptz not null default now()
);

create table public.invites (
  id          bigint generated always as identity primary key,
  inviter     uuid references auth.users(id) on delete cascade,
  invitee     uuid not null unique references auth.users(id) on delete cascade,
  year        int  not null,
  created_at  timestamptz not null default now(),
  rewarded_at timestamptz
);
create index invites_inviter_year on public.invites (inviter, year);

create table public.activity_days (
  user_id uuid not null references auth.users(id) on delete cascade,
  day     date not null,
  primary key (user_id, day)
);

create table public.rewards (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references auth.users(id) on delete cascade,
  invite_id  bigint not null unique references public.invites(id) on delete cascade,
  days       int  not null check (days > 0),
  year       int  not null,
  granted_at timestamptz not null default now()
);

alter table public.profiles      enable row level security;
alter table public.invites       enable row level security;
alter table public.activity_days enable row level security;
alter table public.rewards       enable row level security;
-- Só leitura do que é meu. Sem políticas de escrita: o navegador não consegue alterar nada disto.
create policy "perfil: ler o meu"   on public.profiles      for select to authenticated using (user_id = (select auth.uid()));
create policy "convites: os meus"   on public.invites       for select to authenticated using (inviter = (select auth.uid()) or invitee = (select auth.uid()));
create policy "dias: os meus"       on public.activity_days for select to authenticated using (user_id = (select auth.uid()));
create policy "premios: os meus"    on public.rewards       for select to authenticated using (user_id = (select auth.uid()));

-- Cria o perfil quando a conta nasce.
create or replace function public.criar_perfil()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into public.profiles (user_id) values (new.id) on conflict do nothing;
  return new;
end $$;
create trigger criar_perfil after insert on auth.users
  for each row execute function public.criar_perfil();

-- Regras dos convites (validadas aqui, nunca no navegador)
--   até 3 convites por conta por ano; o amigo ganha 14 dias;
--   quem convidou ganha 7 dias quando o amigo usa o site em 3 dias diferentes; máximo 21 dias por ano.
create or replace function public.aceitar_convite(codigo text)
returns text language plpgsql security definer set search_path = '' as $$
declare
  eu uuid := auth.uid();
  quem uuid;
  ano int := extract(year from (now() at time zone 'Europe/Lisbon'))::int;
  nasceu timestamptz;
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
  insert into public.invites (inviter, invitee, year) values (quem, eu, ano);
  update public.profiles set invited_by = quem, trial_until = now() + interval '14 days' where user_id = eu;
  return 'ok';
end $$;

-- Marca o dia de uso (data do servidor) e entrega o prémio quando for caso disso.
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
  select coalesce(sum(days),0) into ganho from public.rewards where user_id = c.inviter and year = c.year;
  update public.invites set rewarded_at = now() where id = c.id;
  if ganho + 7 <= 21 then
    insert into public.rewards (user_id, invite_id, days, year) values (c.inviter, c.id, 7, c.year);
  end if;
end $$;

-- Resumo para a página "Convites".
create or replace function public.meu_estado()
returns json language sql stable security definer set search_path = '' as $$
  select json_build_object(
    'codigo', p.invite_code,
    'teste_ate', p.trial_until,
    'convites_ano', (select count(*) from public.invites i where i.inviter = p.user_id and i.year = extract(year from (now() at time zone 'Europe/Lisbon'))::int),
    'convites_ativos', (select count(*) from public.invites i where i.inviter = p.user_id and i.rewarded_at is not null),
    'dias_ganhos_ano', (select coalesce(sum(r.days),0) from public.rewards r where r.user_id = p.user_id and r.year = extract(year from (now() at time zone 'Europe/Lisbon'))::int)
  ) from public.profiles p where p.user_id = auth.uid()
$$;

-- Usado pela tarefa semanal para o projeto não pausar.
create or replace function public.ping()
returns int language sql stable set search_path = '' as $$ select 1 $$;

-- Permissões das tabelas: neste projeto nada fica acessível por omissão, por isso é tudo explícito.
revoke all on public.items, public.profiles, public.invites, public.activity_days, public.rewards from public, anon, authenticated;
grant select, insert, update, delete on public.items to authenticated;
grant select on public.profiles, public.invites, public.activity_days, public.rewards to authenticated;

revoke execute on function public.aceitar_convite(text), public.marcar_dia(), public.meu_estado() from public, anon;
grant  execute on function public.aceitar_convite(text), public.marcar_dia(), public.meu_estado() to authenticated;
revoke execute on function public.criar_perfil(), public.items_antes_de_gravar() from public, anon, authenticated;
grant  execute on function public.ping() to anon, authenticated;

------------------------------------------------------------
-- 3. Fotos: pasta privada por pessoa, máximo 50 fotos, até 1 MB cada
------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('fotos', 'fotos', false, 1048576, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;

create or replace function public.fotos_contagem()
returns int language sql stable security definer set search_path = '' as $$
  select count(*)::int from storage.objects where bucket_id = 'fotos' and owner_id = auth.uid()::text
$$;
revoke execute on function public.fotos_contagem() from public, anon;
grant  execute on function public.fotos_contagem() to authenticated;

create policy "fotos: ver as minhas" on storage.objects for select to authenticated
  using (bucket_id = 'fotos' and (storage.foldername(name))[1] = (select auth.uid())::text);
create policy "fotos: enviar (máx. 50)" on storage.objects for insert to authenticated
  with check (bucket_id = 'fotos' and (storage.foldername(name))[1] = (select auth.uid())::text and public.fotos_contagem() < 50);
create policy "fotos: apagar as minhas" on storage.objects for delete to authenticated
  using (bucket_id = 'fotos' and (storage.foldername(name))[1] = (select auth.uid())::text);
