-- Schema PostgreSQL no Supabase para persistência assíncrona do Chatbot (voz, texto, FSRS-7, BKT/Graph-KT e R2)
create table if not exists public.chatbot_conversations (
  id text primary key,
  title text not null default 'Nova conversa',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.chatbot_messages (
  id bigint generated always as identity primary key,
  conversation_id text not null references public.chatbot_conversations(id) on delete cascade,
  role text not null check (role in ('user', 'assistant')),
  content text not null,
  thinking text not null default '',
  source text not null default 'text' check (source in ('text', 'voice', 'camera')),
  created_at timestamptz not null default now()
);

create index if not exists idx_chatbot_messages_conv_created
  on public.chatbot_messages(conversation_id, created_at asc);

-- Estado combinado FSRS-7 (34 params: S_long, S_short, D) + BKT/Graph-KT (P(L_t) e DAG de pré-requisitos)
create table if not exists public.chatbot_kc_states (
  user_id text not null default 'default',
  kc_id text not null,
  track text not null check (track in ('enem', 'concurso')),
  area text not null default 'Geral',
  title text not null,
  description text not null default '',
  prerequisites jsonb not null default '[]'::jsonb,
  stability double precision not null default 0,
  stability_fast double precision not null default 0,
  difficulty double precision not null default 5.0,
  reps integer not null default 0,
  lapses integer not null default 0,
  mastery_prob double precision not null default 0.15 check (mastery_prob >= 0 and mastery_prob <= 1),
  attempts integer not null default 0,
  correct_count integer not null default 0,
  last_review_at timestamptz,
  due_at timestamptz,
  updated_at timestamptz not null default now(),
  primary key (user_id, kc_id)
);

create index if not exists idx_chatbot_kc_states_user_track_due
  on public.chatbot_kc_states(user_id, track, due_at asc nulls last);

-- Histórico imutável de revisões FSRS-7 (para otimização futura dos 34 parâmetros e auditoria)
create table if not exists public.chatbot_review_logs (
  id bigint generated always as identity primary key,
  user_id text not null default 'default',
  kc_id text not null,
  rating smallint not null check (rating between 1 and 4),
  elapsed_days double precision not null default 0,
  scheduled_days double precision not null default 0,
  retrievability double precision not null default 0,
  mastery_before double precision not null default 0.15,
  mastery_after double precision not null default 0.15,
  source text not null default 'chat',
  note text not null default '',
  created_at timestamptz not null default now()
);

create index if not exists idx_chatbot_review_logs_user_kc_created
  on public.chatbot_review_logs(user_id, kc_id, created_at desc);

-- Metadados de mídias intencionais armazenadas no Cloudflare R2 (nunca frames efêmeros ao vivo)
create table if not exists public.chatbot_media_assets (
  id bigint generated always as identity primary key,
  user_id text not null default 'default',
  conversation_id text references public.chatbot_conversations(id) on delete set null,
  r2_key text not null unique,
  kind text not null check (kind in ('snapshots', 'essays', 'attachments', 'audio', 'tmp')),
  mime_type text not null default 'image/jpeg',
  bytes_size bigint not null default 0,
  ocr_text text not null default '',
  ocr_engine text not null default '',
  highlights jsonb not null default '[]'::jsonb,
  created_at timestamptz not null default now(),
  expires_at timestamptz
);

create index if not exists idx_chatbot_media_assets_conv
  on public.chatbot_media_assets(conversation_id, created_at desc);

-- RLS obrigatório em todas as tabelas do schema public (acesso exclusivo via backend service_role)
alter table public.chatbot_conversations enable row level security;
alter table public.chatbot_messages enable row level security;
alter table public.chatbot_kc_states enable row level security;
alter table public.chatbot_review_logs enable row level security;
alter table public.chatbot_media_assets enable row level security;

revoke all on table public.chatbot_conversations from anon, authenticated;
revoke all on table public.chatbot_messages from anon, authenticated;
revoke all on table public.chatbot_kc_states from anon, authenticated;
revoke all on table public.chatbot_review_logs from anon, authenticated;
revoke all on table public.chatbot_media_assets from anon, authenticated;

grant all on table public.chatbot_conversations to service_role;
grant all on table public.chatbot_messages to service_role;
grant all on table public.chatbot_kc_states to service_role;
grant all on table public.chatbot_review_logs to service_role;
grant all on table public.chatbot_media_assets to service_role;

drop policy if exists "chatbot_service_all_conv" on public.chatbot_conversations;
drop policy if exists "chatbot_service_all_msg" on public.chatbot_messages;

-- Banco real de provas/questões ENEM + parâmetros oficiais TRI (ML3/3PL) + simulados
create table if not exists public.chatbot_enem_exams (
  year smallint primary key check (year between 1998 and 2100),
  title text not null,
  format_era text not null check (format_era in ('antigo_tct', 'novo_tri')),
  has_tri boolean not null default false,
  official_question_count smallint not null default 180,
  ingested_question_count smallint not null default 0,
  tri_calibrated_count smallint not null default 0,
  portal_url text not null default 'https://www.gov.br/inep/pt-br/areas-de-atuacao/avaliacao-e-exames-educacionais/enem/provas-e-gabaritos',
  day1_pdf_url text not null default '',
  day2_pdf_url text not null default '',
  day1_key_url text not null default '',
  day2_key_url text not null default '',
  notes text not null default '',
  updated_at timestamptz not null default now()
);

create table if not exists public.chatbot_enem_questions (
  id text primary key,
  year smallint not null references public.chatbot_enem_exams(year) on delete cascade,
  question_index smallint not null check (question_index > 0),
  area text not null check (area in ('LC', 'CH', 'CN', 'MT')),
  discipline text not null default '',
  language text not null default '',
  caderno_cor text not null default 'AZUL',
  title text not null default '',
  context text not null default '',
  alternatives_intro text not null default '',
  alternatives jsonb not null default '[]'::jsonb,
  correct_alternative text not null default '' check (correct_alternative in ('', 'A', 'B', 'C', 'D', 'E')),
  is_canceled boolean not null default false,
  files jsonb not null default '[]'::jsonb,
  image_descriptions jsonb not null default '[]'::jsonb,
  co_item bigint,
  co_habilidade smallint check (co_habilidade is null or co_habilidade between 1 and 30),
  eixo_cognitivo text not null default '' check (eixo_cognitivo in ('', 'DL', 'CF', 'SP', 'CA', 'EP')),
  param_a double precision,
  param_b double precision,
  param_c double precision,
  difficulty_band text not null default 'media' check (difficulty_band in ('facil', 'media', 'dificil', 'muito_dificil')),
  distractor_rationales jsonb not null default '{}'::jsonb,
  is_ai_generated boolean not null default false,
  anchor_question_ids jsonb not null default '[]'::jsonb,
  source text not null default '',
  created_at timestamptz not null default now()
);

create index if not exists idx_chatbot_enem_q_year_area_num
  on public.chatbot_enem_questions (year desc, area, question_index asc);

create index if not exists idx_chatbot_enem_q_area_hab_b
  on public.chatbot_enem_questions (area, co_habilidade, param_b)
  where is_canceled = false;

create index if not exists idx_chatbot_enem_q_ai_flag
  on public.chatbot_enem_questions (is_ai_generated, area, year desc);

create index if not exists idx_chatbot_enem_q_fts_pt
  on public.chatbot_enem_questions
  using gin (to_tsvector('portuguese', coalesce(title, '') || ' ' || coalesce(context, '') || ' ' || coalesce(alternatives_intro, '')));

create table if not exists public.chatbot_enem_simulados (
  id text primary key,
  user_id text not null default 'default',
  title text not null,
  mode text not null check (mode in ('real', 'hybrid', 'ai_predictive', 'adaptive_tri')),
  target_count smallint not null check (target_count between 1 and 200),
  areas jsonb not null default '["LC","CH","CN","MT"]'::jsonb,
  question_ids jsonb not null default '[]'::jsonb,
  blueprint jsonb not null default '{}'::jsonb,
  answers jsonb not null default '{}'::jsonb,
  tri_results jsonb not null default '{}'::jsonb,
  status text not null default 'open' check (status in ('open', 'in_progress', 'completed')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists idx_chatbot_enem_sim_user_updated
  on public.chatbot_enem_simulados (user_id, updated_at desc);

alter table public.chatbot_enem_exams enable row level security;
alter table public.chatbot_enem_questions enable row level security;
alter table public.chatbot_enem_simulados enable row level security;

revoke all on table public.chatbot_enem_exams from anon, authenticated;
revoke all on table public.chatbot_enem_questions from anon, authenticated;
revoke all on table public.chatbot_enem_simulados from anon, authenticated;

grant all on table public.chatbot_enem_exams to service_role;
grant all on table public.chatbot_enem_questions to service_role;
grant all on table public.chatbot_enem_simulados to service_role;
