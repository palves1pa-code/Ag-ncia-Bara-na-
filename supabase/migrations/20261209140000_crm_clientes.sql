-- CRM de leads dos clientes (kanban por cliente, etapas personalizáveis, distribuição entre executivos)

alter table public.clientes
  add column if not exists crm_ativo boolean not null default false,
  add column if not exists crm_token text unique,
  add column if not exists marca_cor text check (marca_cor is null or marca_cor ~ '^#[0-9A-Fa-f]{6}$'),
  add column if not exists marca_logo_url text;

-- Equipe de vendas do cliente: quem é gestor (vê tudo) e quem é executivo (vê só os próprios leads)
create table if not exists public.crm_membros (
  perfil_id uuid primary key references public.perfis(id) on delete cascade,
  cliente_id uuid not null references public.clientes(id) on delete cascade,
  papel text not null default 'executivo' check (papel in ('gestor','executivo')),
  recebe_leads boolean not null default true,
  ativo boolean not null default true,
  ultimo_lead_em timestamptz,
  criado_em timestamptz not null default now()
);

create table if not exists public.crm_etapas (
  id uuid primary key default gen_random_uuid(),
  cliente_id uuid not null references public.clientes(id) on delete cascade,
  nome text not null check (char_length(btrim(nome)) between 1 and 60),
  cor text not null default '#23426B' check (cor ~ '^#[0-9A-Fa-f]{6}$'),
  ordem int not null default 0,
  tipo text not null default 'aberta' check (tipo in ('aberta','ganho','perdido')),
  criado_em timestamptz not null default now()
);
create index if not exists crm_etapas_cliente on public.crm_etapas (cliente_id, ordem);

create table if not exists public.crm_leads (
  id uuid primary key default gen_random_uuid(),
  cliente_id uuid not null references public.clientes(id) on delete cascade,
  etapa_id uuid references public.crm_etapas(id) on delete set null,
  responsavel_id uuid references public.perfis(id) on delete set null,
  nome text not null check (char_length(btrim(nome)) between 1 and 160),
  empresa text, email text, telefone text, interesse text, mensagem text,
  origem text not null default 'Site', pagina text,
  valor numeric(12,2),
  dados jsonb not null default '{}'::jsonb,
  etapa_em timestamptz not null default now(),
  criado_em timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
);
create index if not exists crm_leads_cliente on public.crm_leads (cliente_id, etapa_id);
create index if not exists crm_leads_resp on public.crm_leads (responsavel_id);

create table if not exists public.crm_atividades (
  id uuid primary key default gen_random_uuid(),
  lead_id uuid not null references public.crm_leads(id) on delete cascade,
  autor_id uuid references public.perfis(id) on delete set null,
  tipo text not null default 'nota' check (tipo in ('nota','etapa','responsavel','criado','contato')),
  texto text not null check (char_length(texto) between 1 and 4000),
  criado_em timestamptz not null default now()
);
create index if not exists crm_ativ_lead on public.crm_atividades (lead_id, criado_em);

-- ---------- permissões
create or replace function privado.crm_papel(c uuid) returns text
language sql stable security definer set search_path = '' as $$
  select case
    when privado.is_equipe() then 'agencia'
    when privado.cliente_atual() is distinct from c then null
    else coalesce((select m.papel from public.crm_membros m where m.perfil_id = auth.uid() and m.ativo), 'gestor')
  end
$$;

create or replace function privado.crm_lead_visivel(l uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.crm_leads x where x.id = l and (
    privado.crm_papel(x.cliente_id) in ('agencia','gestor')
    or (privado.crm_papel(x.cliente_id) = 'executivo' and x.responsavel_id = auth.uid())))
$$;

alter table public.crm_membros enable row level security;
alter table public.crm_etapas enable row level security;
alter table public.crm_leads enable row level security;
alter table public.crm_atividades enable row level security;

create policy crm_membros_ler on public.crm_membros for select using (privado.crm_papel(cliente_id) is not null);
create policy crm_membros_gerir on public.crm_membros for all using (privado.crm_papel(cliente_id) in ('agencia','gestor'))
  with check (privado.crm_papel(cliente_id) in ('agencia','gestor')
    and exists (select 1 from public.perfis p where p.id = perfil_id and p.cliente_id = crm_membros.cliente_id));

create policy crm_etapas_ler on public.crm_etapas for select using (privado.crm_papel(cliente_id) is not null);
create policy crm_etapas_gerir on public.crm_etapas for all using (privado.crm_papel(cliente_id) in ('agencia','gestor'))
  with check (privado.crm_papel(cliente_id) in ('agencia','gestor'));

create policy crm_leads_ler on public.crm_leads for select using (privado.crm_lead_visivel(id));
create policy crm_leads_inserir on public.crm_leads for insert with check (privado.crm_papel(cliente_id) is not null);
create policy crm_leads_editar on public.crm_leads for update using (privado.crm_lead_visivel(id))
  with check (privado.crm_papel(cliente_id) in ('agencia','gestor')
    or (privado.crm_papel(cliente_id) = 'executivo' and responsavel_id = auth.uid()));
create policy crm_leads_excluir on public.crm_leads for delete using (privado.crm_papel(cliente_id) in ('agencia','gestor'));

create policy crm_ativ_ler on public.crm_atividades for select using (privado.crm_lead_visivel(lead_id));
create policy crm_ativ_inserir on public.crm_atividades for insert with check (privado.crm_lead_visivel(lead_id) and autor_id = auth.uid() and tipo in ('nota','contato'));

grant select, insert, update, delete on public.crm_membros, public.crm_etapas, public.crm_leads to authenticated;
grant select, insert on public.crm_atividades to authenticated;

-- ---------- distribuição (rodízio) e histórico
create or replace function privado.crm_proximo_responsavel(c uuid) returns uuid
language plpgsql security definer set search_path = '' as $$
declare r uuid;
begin
  select m.perfil_id into r from public.crm_membros m
   where m.cliente_id = c and m.ativo and m.recebe_leads
   order by m.ultimo_lead_em nulls first, m.criado_em
   limit 1 for update skip locked;
  if r is not null then update public.crm_membros set ultimo_lead_em = now() where perfil_id = r; end if;
  return r;
end $$;

create or replace function privado.crm_lead_antes() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' then
    if new.etapa_id is null then
      select id into new.etapa_id from public.crm_etapas where cliente_id = new.cliente_id order by ordem, criado_em limit 1;
    end if;
    -- executivo cadastrando à mão fica como responsável; senão entra no rodízio
    if new.responsavel_id is null then
      if privado.crm_papel(new.cliente_id) = 'executivo' then new.responsavel_id := auth.uid();
      else new.responsavel_id := privado.crm_proximo_responsavel(new.cliente_id); end if;
    end if;
    new.etapa_em := now(); new.criado_em := now(); new.atualizado_em := now();
  else
    new.atualizado_em := now();
    if new.etapa_id is distinct from old.etapa_id then new.etapa_em := now(); end if;
    -- executivo não redistribui lead
    if new.responsavel_id is distinct from old.responsavel_id and privado.crm_papel(new.cliente_id) = 'executivo' then
      raise exception 'Somente o gestor pode trocar o responsável';
    end if;
    new.cliente_id := old.cliente_id;
  end if;
  return new;
end $$;
drop trigger if exists crm_lead_antes on public.crm_leads;
create trigger crm_lead_antes before insert or update on public.crm_leads for each row execute function privado.crm_lead_antes();

create or replace function privado.crm_lead_depois() returns trigger
language plpgsql security definer set search_path = '' as $$
declare n text;
begin
  if tg_op = 'INSERT' then
    insert into public.crm_atividades (lead_id, autor_id, tipo, texto)
      values (new.id, auth.uid(), 'criado', case when auth.uid() is null then 'Lead recebido: ' || new.origem else 'Lead cadastrado manualmente' end);
    if new.responsavel_id is not null then
      select coalesce(nome, email) into n from public.perfis where id = new.responsavel_id;
      insert into public.crm_atividades (lead_id, autor_id, tipo, texto) values (new.id, null, 'responsavel', 'Distribuído para ' || coalesce(n, '—'));
    end if;
  else
    if new.etapa_id is distinct from old.etapa_id then
      select nome into n from public.crm_etapas where id = new.etapa_id;
      insert into public.crm_atividades (lead_id, autor_id, tipo, texto) values (new.id, auth.uid(), 'etapa', 'Movido para ' || coalesce(n, '—'));
    end if;
    if new.responsavel_id is distinct from old.responsavel_id then
      select coalesce(nome, email) into n from public.perfis where id = new.responsavel_id;
      insert into public.crm_atividades (lead_id, autor_id, tipo, texto) values (new.id, auth.uid(), 'responsavel', 'Responsável: ' || coalesce(n, 'ninguém'));
    end if;
  end if;
  return null;
end $$;
drop trigger if exists crm_lead_depois on public.crm_leads;
create trigger crm_lead_depois after insert or update on public.crm_leads for each row execute function privado.crm_lead_depois();

-- etapas padrão ao ativar o CRM de um cliente
create or replace function privado.crm_etapas_padrao() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.crm_ativo and not exists (select 1 from public.crm_etapas where cliente_id = new.id) then
    insert into public.crm_etapas (cliente_id, nome, cor, ordem, tipo) values
      (new.id, 'Novo lead', '#23426B', 1, 'aberta'), (new.id, 'Em contato', '#2F7FD1', 2, 'aberta'),
      (new.id, 'Orçamento enviado', '#F5A122', 3, 'aberta'), (new.id, 'Negociação', '#8E5BD6', 4, 'aberta'),
      (new.id, 'Fechado', '#1FA855', 5, 'ganho'), (new.id, 'Perdido', '#9AA5AE', 6, 'perdido');
  end if;
  if new.crm_ativo and new.crm_token is null then new.crm_token := encode(extensions.gen_random_bytes(18), 'hex'); end if;
  return new;
end $$;
drop trigger if exists crm_etapas_padrao on public.clientes;
create trigger crm_etapas_padrao before update of crm_ativo on public.clientes for each row execute function privado.crm_etapas_padrao();
