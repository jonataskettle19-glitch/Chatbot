-- Schema PostgreSQL no Supabase para persistência assíncrona do Chatbot (voz e texto)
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
  source text not null default 'text' check (source in ('text', 'voice')),
  created_at timestamptz not null default now()
);

create index if not exists idx_chatbot_messages_conv_created
  on public.chatbot_messages(conversation_id, created_at asc);

alter table public.chatbot_conversations enable row level security;
alter table public.chatbot_messages enable row level security;

-- Bloqueia acesso público (anon/authenticated) via Data API; o proxy Render usa SUPABASE_SERVICE_ROLE_KEY (bypass RLS).
revoke all on table public.chatbot_conversations from anon, authenticated;
revoke all on table public.chatbot_messages from anon, authenticated;
grant all on table public.chatbot_conversations to service_role;
grant all on table public.chatbot_messages to service_role;

drop policy if exists "chatbot_service_all_conv" on public.chatbot_conversations;
drop policy if exists "chatbot_service_all_msg" on public.chatbot_messages;
