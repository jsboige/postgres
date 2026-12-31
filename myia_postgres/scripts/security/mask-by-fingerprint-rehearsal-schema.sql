-- The schema of the four carrier tables, as measured on the production store on 31/12/2026
-- (information_schema.columns: name and type, in order). Used by the rehearsal: a throwaway
-- PostgreSQL 18.7 that carries the production columns, so that the copy of the scope can be loaded
-- and the apply rehearsed on the same shapes. NO INDEX, NO CONSTRAINT, NO TRIGGER: the rehearsal
-- tests the tool, not the production plan.
CREATE TABLE messages (
  id          bigint,
  task_id     text,
  message_id  text,
  seq         integer,
  role        text,
  content     text,
  tool_calls  jsonb,
  ts          timestamp with time zone);
CREATE TABLE roosync_dashboard_messages (
  id               bigint,
  dashboard_key    text,
  author_machine   text,
  author_workspace text,
  content          text,
  tags             jsonb,
  team_stage       text,
  created_at       timestamp with time zone,
  message_id       text,
  reply_to         text,
  acknowledged_at  jsonb,
  archived_at      timestamp with time zone);
CREATE TABLE roosync_messages (
  id                text,
  thread_id         text,
  from_machine      text,
  from_workspace    text,
  to_machine        text,
  to_workspace      text,
  subject           text,
  body              text,
  priority          text,
  status            text,
  tags              jsonb,
  attachment_refs   jsonb,
  created_at        timestamp with time zone,
  read_at           timestamp with time zone,
  archived_at       timestamp with time zone,
  destroyed_at      timestamp with time zone,
  destroyed_reason  text,
  reminder_sent_at  timestamp with time zone,
  reply_to          text,
  read_by           jsonb,
  options           jsonb,
  read_by_workspace jsonb);
CREATE TABLE roosync_attachments (
  id                text,
  filename          text,
  mime              text,
  size              bigint,
  sha256            text,
  payload           bytea,
  created_at        timestamp with time zone,
  uploader_machine  text,
  uploader_workspace text,
  message_id        text,
  uploaded_at       timestamp with time zone);
