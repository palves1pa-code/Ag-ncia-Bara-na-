-- CRM dos clientes: lista da equipe de vendas + sequências de e-mail por etapa.
-- Os e-mails NUNCA saem da Baraúna: o servidor do cliente (cPanel) busca a fila em crm-email e envia com o remetente dele.

-- ---------- equipe de vendas do cliente (perfis não são legíveis entre si pelo RLS)
create or replace function public.crm_equipe(c uuid)
returns table (id uuid, nome text, login text, papel text, recebe_leads boolean, ativo boolean)
language sql stable security definer set search_path = '' as $$
  select p.id, p.nome,
         case when p.email like '%@clientes.agenciabarauna.com.br' then split_part(p.email, '@', 1) else p.email end,
         m.papel, coalesce(m.recebe_leads, false), coalesce(m.ativo, true)
    from public.perfis p left join public.crm_membros m on m.perfil_id = p.id
   where p.cliente_id = c and p.papel = 'cliente' and privado.crm_papel(c) is not null
   order by p.nome nulls last, p.email
$$;
revoke all on function public.crm_equipe(uuid) from public, anon;
grant execute on function public.crm_equipe(uuid) to authenticated;

-- ---------- sequências
alter table public.crm_leads add column if not exists email_descadastrado boolean not null default false;

alter table public.crm_atividades drop constraint if exists crm_atividades_tipo_check;
alter table public.crm_atividades add constraint crm_atividades_tipo_check check (tipo in ('nota','etapa','responsavel','criado','contato','email'));

create table if not exists public.crm_sequencias (
  id uuid primary key default gen_random_uuid(),
  cliente_id uuid not null references public.clientes(id) on delete cascade,
  etapa_id uuid not null references public.crm_etapas(id) on delete cascade,
  nome text not null check (char_length(btrim(nome)) between 1 and 80),
  ativo boolean not null default false,
  criado_em timestamptz not null default now()
);
create index if not exists crm_seq_etapa on public.crm_sequencias (etapa_id);

create table if not exists public.crm_sequencia_passos (
  id uuid primary key default gen_random_uuid(),
  sequencia_id uuid not null references public.crm_sequencias(id) on delete cascade,
  ordem int not null default 1,
  dias int not null default 0 check (dias between 0 and 365),       -- dias depois de o lead entrar na etapa
  assunto text not null check (char_length(btrim(assunto)) between 1 and 150),
  corpo text not null check (char_length(btrim(corpo)) between 1 and 8000),
  criado_em timestamptz not null default now()
);
create index if not exists crm_passos_seq on public.crm_sequencia_passos (sequencia_id, ordem);

create table if not exists public.crm_envios (
  id uuid primary key default gen_random_uuid(),
  cliente_id uuid not null references public.clientes(id) on delete cascade,
  lead_id uuid not null references public.crm_leads(id) on delete cascade,
  passo_id uuid references public.crm_sequencia_passos(id) on delete set null,
  agendado_para timestamptz not null,
  status text not null default 'agendado' check (status in ('agendado','enviando','enviado','erro','cancelado')),
  tentativas int not null default 0,
  erro text,
  chave text not null unique default encode(extensions.gen_random_bytes(16), 'hex'),
  assunto text, enviado_em timestamptz, pego_em timestamptz,
  criado_em timestamptz not null default now(),
  unique (lead_id, passo_id)
);
create index if not exists crm_envios_fila on public.crm_envios (cliente_id, status, agendado_para);

alter table public.crm_sequencias enable row level security;
alter table public.crm_sequencia_passos enable row level security;
alter table public.crm_envios enable row level security;

create policy crm_seq_ler on public.crm_sequencias for select using (privado.crm_papel(cliente_id) is not null);
create policy crm_seq_gerir on public.crm_sequencias for all using (privado.crm_papel(cliente_id) in ('agencia','gestor'))
  with check (privado.crm_papel(cliente_id) in ('agencia','gestor')
    and exists (select 1 from public.crm_etapas e where e.id = etapa_id and e.cliente_id = crm_sequencias.cliente_id));
create policy crm_passos_ler on public.crm_sequencia_passos for select
  using (exists (select 1 from public.crm_sequencias s where s.id = sequencia_id and privado.crm_papel(s.cliente_id) is not null));
create policy crm_passos_gerir on public.crm_sequencia_passos for all
  using (exists (select 1 from public.crm_sequencias s where s.id = sequencia_id and privado.crm_papel(s.cliente_id) in ('agencia','gestor')))
  with check (exists (select 1 from public.crm_sequencias s where s.id = sequencia_id and privado.crm_papel(s.cliente_id) in ('agencia','gestor')));
create policy crm_envios_ler on public.crm_envios for select using (privado.crm_lead_visivel(lead_id));
create policy crm_envios_cancelar on public.crm_envios for update using (privado.crm_papel(cliente_id) in ('agencia','gestor'))
  with check (status = 'cancelado');

grant select, insert, update, delete on public.crm_sequencias, public.crm_sequencia_passos to authenticated;
grant select, update (status) on public.crm_envios to authenticated;

-- ---------- agenda os e-mails quando o lead entra numa etapa; cancela os pendentes quando sai dela
create or replace function privado.crm_agendar_emails() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'UPDATE' and new.etapa_id is not distinct from old.etapa_id and new.email is not distinct from old.email
     and new.email_descadastrado = old.email_descadastrado then return null; end if;
  update public.crm_envios set status = 'cancelado'
   where lead_id = new.id and status = 'agendado'
     and (new.email_descadastrado or passo_id is null or passo_id not in (
       select p.id from public.crm_sequencia_passos p join public.crm_sequencias s on s.id = p.sequencia_id where s.etapa_id = new.etapa_id));
  if new.email is null or new.email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or new.email_descadastrado or new.etapa_id is null then return null; end if;
  if tg_op = 'UPDATE' and new.etapa_id is not distinct from old.etapa_id and new.email is not distinct from old.email then return null; end if;
  insert into public.crm_envios (cliente_id, lead_id, passo_id, agendado_para, assunto)
  select new.cliente_id, new.id, p.id, now() + make_interval(days => p.dias), p.assunto
    from public.crm_sequencias s join public.crm_sequencia_passos p on p.sequencia_id = s.id
   where s.etapa_id = new.etapa_id and s.ativo
  on conflict (lead_id, passo_id) do update set status = 'agendado', agendado_para = excluded.agendado_para, tentativas = 0, erro = null
    where public.crm_envios.status in ('cancelado','erro');
  return null;
end $$;
drop trigger if exists crm_agendar_emails on public.crm_leads;
create trigger crm_agendar_emails after insert or update on public.crm_leads for each row execute function privado.crm_agendar_emails();

-- ---------- fila para o servidor do cliente (só a Edge Function crm-email, com service role, executa)
create or replace function public.crm_emails_pegar(c uuid, limite int default 20)
returns table (id uuid, chave text, para text, lead_nome text, empresa text, interesse text, responsavel text,
               responsavel_email text, assunto text, corpo text)
language plpgsql security definer set search_path = '' as $$
#variable_conflict use_column
begin
  -- envio travado há mais de 30 min volta para a fila
  update public.crm_envios e set status = 'agendado' where e.cliente_id = c and e.status = 'enviando' and e.pego_em < now() - interval '30 minutes';
  return query
  with alvo as (
    select e.id from public.crm_envios e join public.crm_leads l on l.id = e.lead_id
     where e.cliente_id = c and e.status = 'agendado' and e.agendado_para <= now() and not l.email_descadastrado
     order by e.agendado_para limit least(greatest(limite, 1), 100) for update of e skip locked),
  pegos as (
    update public.crm_envios e set status = 'enviando', pego_em = now(), tentativas = e.tentativas + 1
      from alvo where e.id = alvo.id returning e.*)
  select pg.id, pg.chave, l.email, l.nome, l.empresa, l.interesse, pf.nome, coalesce(pf.email_contato, null), p.assunto, p.corpo
    from pegos pg join public.crm_leads l on l.id = pg.lead_id
    join public.crm_sequencia_passos p on p.id = pg.passo_id
    left join public.perfis pf on pf.id = l.responsavel_id;
end $$;
revoke all on function public.crm_emails_pegar(uuid, int) from public, anon, authenticated;
-- só a service role (Edge Function crm-email)

create or replace function public.crm_emails_resultado(c uuid, envio uuid, ok boolean, msg text default null)
returns void language plpgsql security definer set search_path = '' as $$
declare e public.crm_envios;
begin
  select * into e from public.crm_envios where id = envio and cliente_id = c and status = 'enviando';
  if not found then return; end if;
  if ok then
    update public.crm_envios set status = 'enviado', enviado_em = now(), erro = null where id = envio;
    insert into public.crm_atividades (lead_id, autor_id, tipo, texto) values (e.lead_id, null, 'email', 'E-mail automático enviado: ' || coalesce(e.assunto, ''));
  elsif e.tentativas < 3 then
    update public.crm_envios set status = 'agendado', agendado_para = now() + interval '1 hour', erro = left(msg, 500) where id = envio;
  else
    update public.crm_envios set status = 'erro', erro = left(msg, 500) where id = envio;
    insert into public.crm_atividades (lead_id, autor_id, tipo, texto) values (e.lead_id, null, 'email', 'Falha ao enviar e-mail automático: ' || coalesce(e.assunto, ''));
  end if;
end $$;
revoke all on function public.crm_emails_resultado(uuid, uuid, boolean, text) from public, anon, authenticated;
-- só a service role (Edge Function crm-email)

create or replace function public.crm_emails_sair(chave_envio text) returns boolean
language plpgsql security definer set search_path = '' as $$
declare l uuid;
begin
  select lead_id into l from public.crm_envios where chave = chave_envio;
  if l is null then return false; end if;
  update public.crm_leads set email_descadastrado = true where id = l and not email_descadastrado;
  if found then insert into public.crm_atividades (lead_id, autor_id, tipo, texto) values (l, null, 'email', 'O lead pediu para não receber mais e-mails automáticos'); end if;
  return true;
end $$;
revoke all on function public.crm_emails_sair(text) from public, anon, authenticated;
-- só a service role (Edge Function crm-email)

grant execute on function public.crm_emails_pegar(uuid, int), public.crm_emails_resultado(uuid, uuid, boolean, text), public.crm_emails_sair(text) to service_role;

-- membro desativado perde o acesso ao CRM (antes caía no padrão "gestor")
create or replace function privado.crm_papel(c uuid) returns text
language sql stable security definer set search_path = '' as $$
  select case
    when privado.is_equipe() then 'agencia'
    when privado.cliente_atual() is distinct from c then null
    else (select case when m.perfil_id is null then 'gestor' when m.ativo then m.papel else null end
            from (select 1) x left join public.crm_membros m on m.perfil_id = auth.uid())
  end
$$;
