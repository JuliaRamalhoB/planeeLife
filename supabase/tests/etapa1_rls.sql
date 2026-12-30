-- Prova, com contas falsas, que uma pessoa não vê nem muda os dados de outra, e que as regras dos convites valem.
-- Corre tudo numa transação que é desfeita no fim: não deixa nada na base de dados.
begin;
do $$
declare
  a uuid := gen_random_uuid();
  b uuid := gen_random_uuid();
  c uuid := gen_random_uuid();
  d uuid := gen_random_uuid();
  e uuid := gen_random_uuid();
  velho uuid := gen_random_uuid();
  cod_a text; cod_b text; n int; r text; u uuid; j json;
begin
  foreach u in array array[a,b,c,d,e,velho] loop
    insert into auth.users (id, email, aud, role, created_at)
    values (u, u || '@teste.invalid', 'authenticated', 'authenticated', case when u = velho then now() - interval '30 days' else now() end);
  end loop;
  select invite_code into cod_a from public.profiles where user_id = a;
  select invite_code into cod_b from public.profiles where user_id = b;
  assert cod_a is not null and cod_b is not null, 'perfil não foi criado com a conta';

  -- Conta A
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  set local role authenticated;
  insert into public.items (id, kind, data) values ('x1', 'goal', '{"title":"da A","_m":"2026-12-30T10:00:00.000Z"}');
  select count(*) into n from public.items; assert n = 1, 'A devia ver o seu item';
  -- a alteração mais recente vence
  insert into public.items (id, kind, data) values ('x1', 'goal', '{"title":"antiga","_m":"2026-12-30T09:00:00.000Z"}')
    on conflict (user_id, id) do update set data = excluded.data;
  select data->>'title' into r from public.items where id = 'x1'; assert r = 'da A', 'versão antiga venceu a nova';
  insert into public.items (id, kind, data) values ('x1', 'goal', '{"title":"nova","_m":"2026-12-30T11:00:00.000Z"}')
    on conflict (user_id, id) do update set data = excluded.data;
  select data->>'title' into r from public.items where id = 'x1'; assert r = 'nova', 'versão nova não ficou';
  insert into storage.objects (bucket_id, name, owner_id) values ('fotos', a || '/f1.jpg', a::text);
  select count(*) into n from storage.objects where bucket_id = 'fotos'; assert n = 1, 'A devia ver a sua foto';
  assert public.aceitar_convite(cod_a) = 'proprio_convite', 'aceitou o próprio convite';
  assert public.aceitar_convite('nao-existe') = 'codigo_invalido', 'aceitou código inválido';

  -- Conta B não vê nem mexe no que é da A
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  select count(*) into n from public.items; assert n = 0, 'B vê itens da A';
  update public.items set data = '{}' where user_id = a; get diagnostics n = row_count; assert n = 0, 'B mudou itens da A';
  delete from public.items where user_id = a; get diagnostics n = row_count; assert n = 0, 'B apagou itens da A';
  begin
    insert into public.items (user_id, id, kind, data) values (a, 'x2', 'goal', '{}');
    raise exception 'FALHA: B criou item em nome da A';
  exception when insufficient_privilege then null; end;
  select count(*) into n from public.profiles; assert n = 1, 'B vê perfis de outros';
  select count(*) into n from storage.objects where bucket_id = 'fotos'; assert n = 0, 'B vê fotos da A';
  begin
    insert into storage.objects (bucket_id, name, owner_id) values ('fotos', a || '/f2.jpg', b::text);
    raise exception 'FALHA: B enviou foto para a pasta da A';
  exception when insufficient_privilege then null; end;
  -- prémios e perfil não se mudam a partir do navegador
  begin
    update public.profiles set invite_code = 'batota00' where user_id = b;
    raise exception 'FALHA: B mudou o próprio perfil';
  exception when insufficient_privilege then null; end;
  begin
    insert into public.activity_days (user_id, day) values (b, '2026-01-01');
    raise exception 'FALHA: B inventou dias de uso';
  exception when insufficient_privilege then null; end;

  -- Convites: B, C e D entram; E passa do limite de 3; conta antiga não conta
  assert public.aceitar_convite(cod_a) = 'ok', 'convite da B falhou';
  assert public.aceitar_convite(cod_a) = 'ja_convidado', 'B aceitou duas vezes';
  perform set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, true);
  assert public.aceitar_convite(cod_a) = 'ok', 'convite da C falhou';
  perform set_config('request.jwt.claims', json_build_object('sub', d, 'role', 'authenticated')::text, true);
  assert public.aceitar_convite(cod_a) = 'ok', 'convite da D falhou';
  perform set_config('request.jwt.claims', json_build_object('sub', e, 'role', 'authenticated')::text, true);
  assert public.aceitar_convite(cod_a) = 'limite_do_amigo', 'passou do limite de 3 convites';
  perform set_config('request.jwt.claims', json_build_object('sub', velho, 'role', 'authenticated')::text, true);
  assert public.aceitar_convite(cod_b) = 'conta_antiga', 'conta antiga aceitou convite';

  -- Prémio só ao 3.º dia de uso da B, e uma única vez
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  perform public.marcar_dia();
  reset role;
  select count(*) into n from public.rewards where user_id = a; assert n = 0, 'prémio cedo demais';
  insert into public.activity_days (user_id, day) values (b, current_date + 1), (b, current_date + 2);
  set local role authenticated;
  perform public.marcar_dia(); perform public.marcar_dia();
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  j := public.meu_estado();
  assert (j->>'dias_guardados')::int = 7 and (j->>'convites_ano')::int = 3 and (j->>'convites_ativos')::int = 1, 'estado errado: ' || j::text;

  -- O amigo tem 3 dias guardados
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  assert (public.meu_estado()->>'dias_guardados')::int = 3, 'o amigo devia ter 3 dias';
  -- B apaga a conta: só desaparece o que é da B, e a A mantém os dias que ganhou
  insert into public.items (id, kind, data) values ('b1', 'goal', '{}');
  assert public.apagar_conta() = 'ok', 'apagar conta falhou';
  reset role;
  assert not exists (select 1 from auth.users where id = b) and not exists (select 1 from public.items where user_id = b)
     and not exists (select 1 from public.rewards where user_id = b), 'ficaram dados da B';
  assert exists (select 1 from public.items where user_id = a), 'apagou dados da A';
  set local role authenticated;
  begin
    insert into storage.objects (bucket_id, name, owner_id) values ('fotos', b || '/f.jpg', b::text);
    raise exception 'FALHA: conta apagada ainda envia fotos';
  exception when insufficient_privilege then null; end;
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  assert (public.meu_estado()->>'dias_guardados')::int = 7, 'A perdeu os dias';
  assert public.apagar_conta() = 'tem_fotos', 'apagou a conta com fotos por remover';

  -- Limite de 50 fotos
  for n in 2..50 loop
    insert into storage.objects (bucket_id, name, owner_id) values ('fotos', a || '/f' || n || '.jpg', a::text);
  end loop;
  begin
    insert into storage.objects (bucket_id, name, owner_id) values ('fotos', a || '/f51.jpg', a::text);
    raise exception 'FALHA: passou das 50 fotos';
  exception when insufficient_privilege then null; end;

  -- Sem login não há acesso
  perform set_config('request.jwt.claims', '{"role":"anon"}', true);
  set local role anon;
  begin
    select count(*) into n from public.items;
    raise exception 'FALHA: visitante lê itens';
  exception when insufficient_privilege then null; end;
  begin
    perform public.meu_estado();
    raise exception 'FALHA: visitante chama meu_estado';
  exception when insufficient_privilege then null; end;
  begin
    perform public.apagar_conta();
    raise exception 'FALHA: visitante chama apagar_conta';
  exception when insufficient_privilege then null; end;
  assert public.ping() = 1, 'ping falhou';
  reset role;
end $$;
rollback;
select 'etapa1: todos os testes passaram' as resultado, (select count(*) from auth.users) as contas_que_ficaram;
