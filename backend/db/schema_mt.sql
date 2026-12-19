-- =====================================================================
--  QRES PLATFORM  |  Multi-tenant Email Triage & Routing  |  PostgreSQL 15+
--  Run (superuser / migration role):  psql -v ON_ERROR_STOP=1 -1 -f backend/db/schema_mt.sql
--
--  ISOLATION: 5 layers (ek fail ho to bhi data leak nahi)
--   L1  JWT mein org_id  -> API har transaction ke start par
--         SELECT set_config('app.current_org_id', '<org>', true);   -- true = SET LOCAL
--   L2  Row-Level Security (FORCE) har tenant table par, fail-closed:
--         context nahi set => 0 rows, error nahi, leak nahi
--   L3  Composite FK (org_id, id): org A ka ticket org B ke employee/department
--         se jud hi nahi sakta. (Postgres FK checks RLS BYPASS karte hain --
--         isliye plain FK kaafi nahi, composite zaroori hai.)
--   L4  DB functions org_id parameter se nahi, session context se lete hain,
--         aur har query mein explicit org_id predicate bhi hai (belt + braces)
--   L5  3 alag DB roles, least privilege: app_user, worker_user, platform_fn
--         (password_hash / mailbox ciphertext par column-level REVOKE)
--
--  DEADLOCK RULES
--   * Lock order (hamesha): advisory(message) -> advisory(dept) -> org row
--       (sirf last-admin trigger, leaf lock) -> incident row -> ticket rows ORDER BY id
--   * Advisory lock keys org-scoped hain: org A ka lock org B ko kabhi block nahi karta
--   * Mailbox claim = FOR UPDATE SKIP LOCKED + lease (workers kabhi wait nahi karte)
--   * GOLDEN RULE: EK TRANSACTION = EK WORKFLOW FUNCTION. Row lock ke baad advisory
--       lock maangna order ulta karta hai (stress test mein yahi tootne par deadlock aaya tha)
--   * App retry: SQLSTATE 40P01 / 55P03 par 2-3 baar backoff ke saath. Sab functions retry-safe.
-- =====================================================================

CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS citext;

-- ---------------------------------------------------------------------
-- 0. ROLES (NOLOGIN: login enable karna deployment / setup ka kaam hai)
--    platform_fn kabhi login nahi karta: sirf SECURITY DEFINER functions ka owner hai.
-- ---------------------------------------------------------------------
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'app_user')    THEN CREATE ROLE app_user    NOLOGIN NOBYPASSRLS; END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'worker_user') THEN CREATE ROLE worker_user NOLOGIN NOBYPASSRLS; END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'platform_fn') THEN CREATE ROLE platform_fn NOLOGIN NOBYPASSRLS; END IF;
END $$;
GRANT platform_fn TO CURRENT_USER;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO app_user, worker_user, platform_fn;

-- ---------------------------------------------------------------------
-- 1. ENUM TYPES
-- ---------------------------------------------------------------------
CREATE TYPE user_role          AS ENUM ('admin', 'employee');
CREATE TYPE availability_state AS ENUM ('online', 'busy', 'offline');
CREATE TYPE ticket_priority    AS ENUM ('P0', 'P1', 'P2', 'P3');
CREATE TYPE ticket_status      AS ENUM ('unassigned', 'assigned', 'in_progress', 'solved', 'grouped');
CREATE TYPE incident_status    AS ENUM ('open', 'investigating', 'resolved');
CREATE TYPE message_direction  AS ENUM ('inbound', 'outbound');
CREATE TYPE assignment_reason  AS ENUM
  ('auto', 'manager_reassign', 'dept_transfer', 'incident_grouped', 'user_deactivated');
CREATE TYPE event_type         AS ENUM
  ('created', 'message_added', 'assigned', 'reassigned', 'unassigned',
   'status_changed', 'transferred', 'grouped', 'incident_resolved', 'flagged_review');

-- ---------------------------------------------------------------------
-- 2. TENANT ROOT + MASTER TABLES
-- ---------------------------------------------------------------------
CREATE TABLE organizations (
  id                BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  name              TEXT   NOT NULL CHECK (length(btrim(name)) BETWEEN 2 AND 100),
  slug              CITEXT NOT NULL UNIQUE CHECK (slug ~ '^[a-z0-9][a-z0-9-]{1,38}[a-z0-9]$'),
  is_active         BOOLEAN NOT NULL DEFAULT TRUE,
  allow_ml_training BOOLEAN NOT NULL DEFAULT FALSE,
  created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at        TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE departments (
  id               INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  org_id           BIGINT NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  name             CITEXT NOT NULL,
  default_priority ticket_priority NOT NULL DEFAULT 'P3',
  is_active        BOOLEAN NOT NULL DEFAULT TRUE,
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (org_id, id),
  UNIQUE (org_id, name)
);

CREATE TABLE users (
  id                   BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  org_id               BIGINT NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  name                 TEXT   NOT NULL CHECK (length(btrim(name)) > 0),
  email                CITEXT NOT NULL UNIQUE
                       CHECK (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  password_hash        TEXT   NOT NULL,
  role                 user_role NOT NULL,
  post                 TEXT,
  department_id        INT,
  is_active            BOOLEAN NOT NULL DEFAULT TRUE,
  availability         availability_state NOT NULL DEFAULT 'offline',
  last_seen_at         TIMESTAMPTZ,
  email_verified_at    TIMESTAMPTZ,
  must_change_password BOOLEAN NOT NULL DEFAULT FALSE,
  token_version        INT NOT NULL DEFAULT 1 CHECK (token_version >= 1),
  failed_login_count   INT NOT NULL DEFAULT 0 CHECK (failed_login_count >= 0),
  locked_until         TIMESTAMPTZ,
  created_by           BIGINT,
  created_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (org_id, id),
  FOREIGN KEY (org_id, department_id) REFERENCES departments (org_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (org_id, created_by)    REFERENCES users (org_id, id)       ON DELETE RESTRICT,
  CONSTRAINT employee_needs_department CHECK (role <> 'employee' OR department_id IS NOT NULL)
);
CREATE INDEX users_routing_idx ON users (org_id, department_id) WHERE role = 'employee' AND is_active;

CREATE TABLE priority_rules (
  id            INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  org_id        BIGINT NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  keyword       CITEXT NOT NULL CHECK (length(btrim(keyword::text)) > 0),
  department_id INT,
  priority      ticket_priority NOT NULL,
  is_active     BOOLEAN NOT NULL DEFAULT TRUE,
  FOREIGN KEY (org_id, department_id) REFERENCES departments (org_id, id) ON DELETE RESTRICT
);
CREATE UNIQUE INDEX priority_rules_uq ON priority_rules (org_id, keyword, COALESCE(department_id, 0));

CREATE TABLE model_versions (
  id           INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  name         TEXT NOT NULL,
  version      TEXT NOT NULL,
  algorithm    TEXT,
  macro_f1     NUMERIC(5,4) CHECK (macro_f1 BETWEEN 0 AND 1),
  artifact_uri TEXT,
  trained_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  is_active    BOOLEAN NOT NULL DEFAULT FALSE,
  UNIQUE (name, version)
);
CREATE UNIQUE INDEX one_active_model ON model_versions ((TRUE)) WHERE is_active;

CREATE TABLE mailboxes (
  id                   BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  org_id               BIGINT NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  email                CITEXT NOT NULL UNIQUE,
  display_name         TEXT,
  imap_host            TEXT   NOT NULL,
  imap_port            INT    NOT NULL DEFAULT 993 CHECK (imap_port BETWEEN 1 AND 65535),
  imap_username        TEXT   NOT NULL,
  password_ciphertext  BYTEA  NOT NULL,
  key_version          SMALLINT NOT NULL DEFAULT 1,
  is_active            BOOLEAN NOT NULL DEFAULT TRUE,
  uidvalidity          BIGINT,
  last_uid             BIGINT,
  next_poll_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  lease_until          TIMESTAMPTZ,
  leased_by            TEXT,
  last_polled_at       TIMESTAMPTZ,
  last_error           TEXT,
  consecutive_failures INT NOT NULL DEFAULT 0,
  created_by           BIGINT,
  created_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (org_id, id),
  FOREIGN KEY (org_id, created_by) REFERENCES users (org_id, id) ON DELETE RESTRICT
);
CREATE INDEX mailboxes_due_idx ON mailboxes (next_poll_at) WHERE is_active;

CREATE TABLE email_verification_tokens (
  id         BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  org_id     BIGINT NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  user_id    BIGINT NOT NULL,
  token_hash BYTEA  NOT NULL UNIQUE,
  expires_at TIMESTAMPTZ NOT NULL,
  used_at    TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  FOREIGN KEY (org_id, user_id) REFERENCES users (org_id, id) ON DELETE RESTRICT
);

-- ---------------------------------------------------------------------
-- 3. INCIDENTS + TICKETS
-- ---------------------------------------------------------------------
CREATE TABLE incidents (
  id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  org_id        BIGINT NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  title         TEXT NOT NULL,
  department_id INT NOT NULL,
  status        incident_status NOT NULL DEFAULT 'open',
  assigned_to   BIGINT,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  resolved_at   TIMESTAMPTZ,
  resolved_by   BIGINT,
  UNIQUE (org_id, id),
  FOREIGN KEY (org_id, department_id) REFERENCES departments (org_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (org_id, assigned_to)   REFERENCES users (org_id, id)       ON DELETE RESTRICT,
  FOREIGN KEY (org_id, resolved_by)   REFERENCES users (org_id, id)       ON DELETE RESTRICT,
  CONSTRAINT resolved_consistent CHECK ((status = 'resolved') = (resolved_at IS NOT NULL))
);
CREATE INDEX incidents_open_idx ON incidents (org_id, department_id, created_at DESC) WHERE status <> 'resolved';

CREATE TABLE tickets (
  id                      BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  org_id                  BIGINT NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  mailbox_id              BIGINT,
  sender_email            CITEXT NOT NULL,
  sender_name             TEXT,
  subject                 TEXT NOT NULL DEFAULT '',
  embedding               vector(384),
  department_id           INT NOT NULL,
  predicted_department_id INT NOT NULL,
  confidence              REAL CHECK (confidence BETWEEN 0 AND 1),
  model_version_id        INT REFERENCES model_versions(id) ON DELETE RESTRICT,
  needs_review            BOOLEAN NOT NULL DEFAULT FALSE,
  priority                ticket_priority NOT NULL,
  status                  ticket_status NOT NULL DEFAULT 'unassigned',
  assigned_to             BIGINT,
  assigned_at             TIMESTAMPTZ,
  opened_at               TIMESTAMPTZ,
  solved_at               TIMESTAMPTZ,
  incident_id             BIGINT,
  version                 INT NOT NULL DEFAULT 1,
  created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (org_id, id),
  FOREIGN KEY (org_id, mailbox_id)              REFERENCES mailboxes (org_id, id)   ON DELETE RESTRICT,
  FOREIGN KEY (org_id, department_id)           REFERENCES departments (org_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (org_id, predicted_department_id) REFERENCES departments (org_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (org_id, assigned_to)             REFERENCES users (org_id, id)       ON DELETE RESTRICT,
  FOREIGN KEY (org_id, incident_id)             REFERENCES incidents (org_id, id)   ON DELETE RESTRICT,
  CONSTRAINT status_assignee_consistent CHECK (
        (status IN ('assigned', 'in_progress') AND assigned_to IS NOT NULL)
     OR (status = 'unassigned' AND assigned_to IS NULL)
     OR (status = 'grouped'    AND assigned_to IS NULL AND incident_id IS NOT NULL)
     OR (status = 'solved')),
  CONSTRAINT solved_has_timestamp  CHECK ((status = 'solved') = (solved_at IS NOT NULL)),
  CONSTRAINT in_progress_is_opened CHECK (status <> 'in_progress' OR opened_at IS NOT NULL)
);
CREATE INDEX tickets_open_by_assignee_idx ON tickets (assigned_to) INCLUDE (priority, org_id)
  WHERE status IN ('assigned', 'in_progress');
CREATE INDEX tickets_done_by_assignee_idx ON tickets (assigned_to) WHERE status = 'solved';
CREATE INDEX tickets_dept_status_idx ON tickets (org_id, department_id, status);
CREATE INDEX tickets_feed_idx        ON tickets (org_id, created_at DESC, id DESC);
CREATE INDEX tickets_sender_open_idx ON tickets (org_id, sender_email, created_at DESC) WHERE status <> 'solved';
CREATE INDEX tickets_unassigned_idx  ON tickets (org_id, department_id, created_at) WHERE status = 'unassigned';
CREATE INDEX tickets_incident_idx    ON tickets (incident_id) WHERE incident_id IS NOT NULL;
CREATE INDEX tickets_review_idx      ON tickets (org_id, created_at DESC) WHERE needs_review;

CREATE TABLE ticket_messages (
  id          BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  org_id      BIGINT NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  ticket_id   BIGINT NOT NULL,
  message_id  TEXT   NOT NULL,
  in_reply_to TEXT,
  direction   message_direction NOT NULL DEFAULT 'inbound',
  from_email  CITEXT NOT NULL,
  subject     TEXT,
  body_raw    TEXT NOT NULL,
  body_clean  TEXT NOT NULL,
  received_at TIMESTAMPTZ NOT NULL,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (org_id, message_id),
  FOREIGN KEY (org_id, ticket_id) REFERENCES tickets (org_id, id) ON DELETE RESTRICT
);
CREATE INDEX ticket_messages_ticket_idx ON ticket_messages (ticket_id, received_at);

-- ---------------------------------------------------------------------
-- 4. HISTORY + FEEDBACK + DLQ
-- ---------------------------------------------------------------------
CREATE TABLE ticket_assignments (
  id           BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  org_id       BIGINT NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  ticket_id    BIGINT NOT NULL,
  from_user_id BIGINT,
  to_user_id   BIGINT,
  assigned_by  BIGINT,
  reason       assignment_reason NOT NULL,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  FOREIGN KEY (org_id, ticket_id)    REFERENCES tickets (org_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (org_id, from_user_id) REFERENCES users (org_id, id)   ON DELETE RESTRICT,
  FOREIGN KEY (org_id, to_user_id)   REFERENCES users (org_id, id)   ON DELETE RESTRICT,
  FOREIGN KEY (org_id, assigned_by)  REFERENCES users (org_id, id)   ON DELETE RESTRICT
);
CREATE INDEX ticket_assignments_ticket_idx  ON ticket_assignments (ticket_id, created_at);
CREATE INDEX ticket_assignments_to_user_idx ON ticket_assignments (to_user_id, created_at DESC);

CREATE TABLE ticket_events (
  id         BIGINT GENERATED ALWAYS AS IDENTITY,
  org_id     BIGINT NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  ticket_id  BIGINT NOT NULL,
  actor_id   BIGINT,
  event_type event_type NOT NULL,
  payload    JSONB NOT NULL DEFAULT '{}',
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (id, created_at),
  FOREIGN KEY (org_id, ticket_id) REFERENCES tickets (org_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (org_id, actor_id)  REFERENCES users (org_id, id)   ON DELETE RESTRICT
) PARTITION BY RANGE (created_at);
CREATE INDEX ticket_events_ticket_idx ON ticket_events (ticket_id, created_at);
CREATE TABLE ticket_events_default PARTITION OF ticket_events DEFAULT;

CREATE FUNCTION create_events_partition(p_month date) RETURNS void
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE v_start date := date_trunc('month', p_month)::date;
BEGIN
  EXECUTE format('CREATE TABLE IF NOT EXISTS %I PARTITION OF ticket_events FOR VALUES FROM (%L) TO (%L)',
                 'ticket_events_' || to_char(v_start, 'YYYY_MM'), v_start, (v_start + interval '1 month')::date);
END $$;
SELECT create_events_partition(date_trunc('month', now())::date);
SELECT create_events_partition((date_trunc('month', now()) + interval '1 month')::date);

CREATE TABLE department_corrections (
  id                      BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  org_id                  BIGINT NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  ticket_id               BIGINT NOT NULL,
  predicted_department_id INT NOT NULL,
  corrected_department_id INT NOT NULL,
  corrected_by            BIGINT NOT NULL,
  used_in_model_id        INT REFERENCES model_versions(id) ON DELETE RESTRICT,
  created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
  FOREIGN KEY (org_id, ticket_id)               REFERENCES tickets (org_id, id)     ON DELETE RESTRICT,
  FOREIGN KEY (org_id, predicted_department_id) REFERENCES departments (org_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (org_id, corrected_department_id) REFERENCES departments (org_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (org_id, corrected_by)            REFERENCES users (org_id, id)       ON DELETE RESTRICT
);
CREATE INDEX corrections_unused_idx ON department_corrections (org_id, created_at) WHERE used_in_model_id IS NULL;

CREATE TABLE ingestion_failures (
  id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  org_id          BIGINT NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  mailbox_id      BIGINT,
  message_id      TEXT,
  error           TEXT NOT NULL,
  raw_payload     TEXT,
  attempts        INT NOT NULL DEFAULT 1,
  first_failed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  last_failed_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  resolved_at     TIMESTAMPTZ,
  FOREIGN KEY (org_id, mailbox_id) REFERENCES mailboxes (org_id, id) ON DELETE RESTRICT
);
CREATE UNIQUE INDEX ingestion_failures_open_uq ON ingestion_failures (org_id, message_id)
  WHERE resolved_at IS NULL AND message_id IS NOT NULL;

-- ---------------------------------------------------------------------
-- 5. TENANT CONTEXT + LOCK HELPERS
-- ---------------------------------------------------------------------
CREATE FUNCTION app_org_id() RETURNS bigint
LANGUAGE sql STABLE PARALLEL SAFE AS $$
  SELECT NULLIF(pg_catalog.current_setting('app.current_org_id', true), '')::bigint
$$;

CREATE FUNCTION require_org() RETURNS bigint
LANGUAGE plpgsql STABLE SET search_path = public, pg_temp AS $$
DECLARE v bigint := app_org_id();
BEGIN
  IF v IS NULL THEN
    RAISE EXCEPTION 'no tenant context: app.current_org_id is not set' USING ERRCODE = 'TK010';
  END IF;
  RETURN v;
END $$;

CREATE FUNCTION lock_dept(p_org bigint, p_dept int) RETURNS void
LANGUAGE sql AS $$ SELECT pg_advisory_xact_lock(hashtextextended('dept:' || p_org || ':' || p_dept, 0)) $$;
CREATE FUNCTION lock_message(p_org bigint, p_msg text) RETURNS void
LANGUAGE sql AS $$ SELECT pg_advisory_xact_lock(hashtextextended('msg:' || p_org || ':' || p_msg, 0)) $$;

CREATE FUNCTION ticket_weight(p ticket_priority) RETURNS int
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
  SELECT CASE p WHEN 'P0' THEN 5 WHEN 'P1' THEN 3 WHEN 'P2' THEN 2 ELSE 1 END
$$;

CREATE FUNCTION is_org_admin(p_user bigint) RETURNS boolean
LANGUAGE sql STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM users u
                  WHERE u.id = p_user AND u.org_id = app_org_id() AND u.role = 'admin' AND u.is_active)
$$;

-- ---------------------------------------------------------------------
-- 6. TRIGGERS
-- ---------------------------------------------------------------------
CREATE FUNCTION trg_touch() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN NEW.updated_at := now(); RETURN NEW; END $$;

CREATE FUNCTION trg_ticket_touch() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.updated_at := now();
  IF (NEW.status, NEW.assigned_to, NEW.department_id)
     IS DISTINCT FROM (OLD.status, OLD.assigned_to, OLD.department_id) THEN
    NEW.version := OLD.version + 1;
  END IF;
  RETURN NEW;
END $$;

CREATE FUNCTION trg_append_only() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RAISE EXCEPTION '% is append-only', TG_TABLE_NAME USING ERRCODE = 'TK009'; END $$;

CREATE FUNCTION trg_immutable_tenant() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.org_id IS DISTINCT FROM OLD.org_id OR NEW.id IS DISTINCT FROM OLD.id THEN
    RAISE EXCEPTION 'org_id / id are immutable' USING ERRCODE = 'TK012';
  END IF;
  RETURN NEW;
END $$;

CREATE TRIGGER orgs_touch      BEFORE UPDATE ON organizations FOR EACH ROW EXECUTE FUNCTION trg_touch();
CREATE TRIGGER users_touch     BEFORE UPDATE ON users         FOR EACH ROW EXECUTE FUNCTION trg_touch();
CREATE TRIGGER mailboxes_touch BEFORE UPDATE ON mailboxes     FOR EACH ROW EXECUTE FUNCTION trg_touch();
CREATE TRIGGER tickets_touch   BEFORE UPDATE ON tickets       FOR EACH ROW EXECUTE FUNCTION trg_ticket_touch();
CREATE TRIGGER events_immutable      BEFORE UPDATE OR DELETE ON ticket_events      FOR EACH ROW EXECUTE FUNCTION trg_append_only();
CREATE TRIGGER assignments_immutable BEFORE UPDATE OR DELETE ON ticket_assignments FOR EACH ROW EXECUTE FUNCTION trg_append_only();
CREATE TRIGGER messages_immutable    BEFORE UPDATE OR DELETE ON ticket_messages    FOR EACH ROW EXECUTE FUNCTION trg_append_only();
CREATE TRIGGER users_tenant_fixed     BEFORE UPDATE ON users     FOR EACH ROW EXECUTE FUNCTION trg_immutable_tenant();
CREATE TRIGGER tickets_tenant_fixed   BEFORE UPDATE ON tickets   FOR EACH ROW EXECUTE FUNCTION trg_immutable_tenant();
CREATE TRIGGER mailboxes_tenant_fixed BEFORE UPDATE ON mailboxes FOR EACH ROW EXECUTE FUNCTION trg_immutable_tenant();

-- ---------------------------------------------------------------------
-- 7. PLATFORM FUNCTIONS (SECURITY DEFINER, owner = platform_fn)
-- ---------------------------------------------------------------------
GRANT CREATE ON SCHEMA public TO platform_fn;
SET ROLE platform_fn;

CREATE FUNCTION seed_org_defaults(p_org bigint) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  INSERT INTO departments (org_id, name, default_priority) VALUES
    (p_org, 'UI', 'P3'), (p_org, 'Backend', 'P2'), (p_org, 'Payment', 'P1'),
    (p_org, 'Delivery', 'P2'), (p_org, 'Account', 'P2');
  INSERT INTO priority_rules (org_id, keyword, department_id, priority) VALUES
    (p_org, 'fraud', NULL, 'P0'), (p_org, 'hacked', NULL, 'P0'), (p_org, 'unauthorized', NULL, 'P0'),
    (p_org, 'money deducted', NULL, 'P0'), (p_org, 'account locked', NULL, 'P1'),
    (p_org, 'payment failed', NULL, 'P1'), (p_org, 'refund', NULL, 'P1'), (p_org, 'not delivered', NULL, 'P2');
END $$;

CREATE FUNCTION signup_workspace(p_org_name text, p_slug citext, p_admin_name text, p_admin_email citext,
                                 p_password_hash text, p_verify_token_hash bytea,
                                 p_verify_ttl interval DEFAULT '24 hours')
RETURNS TABLE (out_org_id bigint, out_user_id bigint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_org bigint; v_user bigint;
BEGIN
  INSERT INTO organizations (name, slug) VALUES (btrim(p_org_name), p_slug) RETURNING id INTO v_org;
  PERFORM seed_org_defaults(v_org);
  INSERT INTO users (org_id, name, email, password_hash, role)
  VALUES (v_org, btrim(p_admin_name), p_admin_email, p_password_hash, 'admin') RETURNING id INTO v_user;
  INSERT INTO email_verification_tokens (org_id, user_id, token_hash, expires_at)
  VALUES (v_org, v_user, p_verify_token_hash, now() + p_verify_ttl);
  out_org_id := v_org; out_user_id := v_user; RETURN NEXT;
END $$;

CREATE FUNCTION auth_lookup_user(p_email citext)
RETURNS TABLE (out_user_id bigint, out_org_id bigint, out_password_hash text, out_role user_role,
               out_is_active boolean, out_email_verified boolean, out_org_active boolean,
               out_locked_until timestamptz, out_must_change_password boolean, out_token_version int)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT u.id, u.org_id, u.password_hash, u.role, u.is_active, u.email_verified_at IS NOT NULL,
         o.is_active, u.locked_until, u.must_change_password, u.token_version
    FROM users u JOIN organizations o ON o.id = u.org_id
   WHERE u.email = p_email
$$;

CREATE FUNCTION record_login(p_user bigint, p_success boolean,
                             p_max_failures int DEFAULT 5, p_lock interval DEFAULT '15 minutes')
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp AS $$
  UPDATE users
     SET failed_login_count = CASE
           WHEN p_success THEN 0
           WHEN locked_until IS NOT NULL AND locked_until > now() THEN failed_login_count
           ELSE failed_login_count + 1
         END,
         locked_until = CASE
           WHEN p_success THEN NULL
           WHEN locked_until IS NOT NULL AND locked_until > now() THEN locked_until
           WHEN failed_login_count + 1 >= p_max_failures THEN now() + p_lock
           ELSE locked_until
         END
   WHERE id = p_user
     AND (NOT p_success OR failed_login_count > 0 OR locked_until IS NOT NULL)
$$;

CREATE FUNCTION verify_email(p_token_hash bytea) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_user bigint;
BEGIN
  UPDATE email_verification_tokens SET used_at = now()
   WHERE token_hash = p_token_hash AND used_at IS NULL AND expires_at > now()
  RETURNING user_id INTO v_user;
  IF v_user IS NULL THEN RETURN NULL; END IF;
  UPDATE users SET email_verified_at = COALESCE(email_verified_at, now()) WHERE id = v_user;
  RETURN v_user;
END $$;

CREATE FUNCTION resend_verification_token(
  p_email citext, p_new_token_hash bytea,
  p_verify_ttl interval DEFAULT '24 hours', p_cooldown interval DEFAULT '60 seconds'
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_org bigint; v_user bigint; v_last timestamptz;
BEGIN
  SELECT u.org_id, u.id INTO v_org, v_user
    FROM users u JOIN organizations o ON o.id = u.org_id
   WHERE u.email = p_email AND u.is_active AND o.is_active AND u.email_verified_at IS NULL
   FOR UPDATE OF u;
  IF NOT FOUND THEN RETURN NULL; END IF;

  SELECT MAX(created_at) INTO v_last FROM email_verification_tokens WHERE user_id = v_user;
  IF v_last IS NOT NULL AND now() - v_last < p_cooldown THEN RETURN NULL; END IF;

  UPDATE email_verification_tokens SET used_at = now()
   WHERE user_id = v_user AND used_at IS NULL;
  INSERT INTO email_verification_tokens (org_id, user_id, token_hash, expires_at)
  VALUES (v_org, v_user, p_new_token_hash, now() + p_verify_ttl);
  RETURN v_user;
END $$;

CREATE FUNCTION claim_mailbox(p_worker text, p_lease interval DEFAULT '5 minutes')
RETURNS TABLE (out_mailbox_id bigint, out_org_id bigint, out_email citext, out_imap_host text,
               out_imap_port int, out_imap_username text, out_password_ciphertext bytea,
               out_key_version smallint, out_uidvalidity bigint, out_last_uid bigint)
LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp AS $$
  WITH c AS (
    SELECT m.id
      FROM mailboxes m JOIN organizations o ON o.id = m.org_id
     WHERE m.is_active AND o.is_active
       AND m.next_poll_at <= now()
       AND (m.lease_until IS NULL OR m.lease_until < now())
     ORDER BY m.next_poll_at
     LIMIT 1
     FOR UPDATE OF m SKIP LOCKED)
  UPDATE mailboxes m SET lease_until = now() + p_lease, leased_by = p_worker
    FROM c WHERE m.id = c.id
  RETURNING m.id, m.org_id, m.email, m.imap_host, m.imap_port, m.imap_username,
            m.password_ciphertext, m.key_version, m.uidvalidity, m.last_uid
$$;

CREATE FUNCTION release_mailbox(p_id bigint, p_worker text, p_ok boolean, p_uidvalidity bigint,
                                p_last_uid bigint, p_error text DEFAULT NULL,
                                p_interval interval DEFAULT '30 seconds')
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  UPDATE mailboxes
     SET lease_until = NULL, leased_by = NULL, last_polled_at = now(),
         uidvalidity = CASE WHEN p_ok THEN p_uidvalidity ELSE uidvalidity END,
         last_uid    = CASE WHEN p_ok THEN p_last_uid ELSE last_uid END,
         consecutive_failures = CASE WHEN p_ok THEN 0 ELSE consecutive_failures + 1 END,
         last_error  = CASE WHEN p_ok THEN NULL ELSE left(p_error, 500) END,
         next_poll_at = now() + CASE WHEN p_ok THEN p_interval
                                     ELSE LEAST(interval '1 hour', p_interval * power(2, LEAST(consecutive_failures, 6))) END
   WHERE id = p_id AND leased_by = p_worker;
  RETURN FOUND;
END $$;

CREATE FUNCTION trg_keep_one_admin() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  PERFORM 1 FROM organizations WHERE id = OLD.org_id FOR NO KEY UPDATE;
  PERFORM 1 FROM users WHERE org_id = OLD.org_id AND role = 'admin' AND is_active AND id <> OLD.id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cannot remove the last active admin of the organization' USING ERRCODE = 'TK011';
  END IF;
  RETURN CASE TG_OP WHEN 'DELETE' THEN OLD ELSE NEW END;
END $$;

RESET ROLE;
REVOKE CREATE ON SCHEMA public FROM platform_fn;

CREATE TRIGGER users_keep_admin BEFORE UPDATE OF role, is_active ON users FOR EACH ROW
  WHEN (OLD.role = 'admin' AND OLD.is_active AND (NEW.role <> 'admin' OR NOT NEW.is_active))
  EXECUTE FUNCTION trg_keep_one_admin();
CREATE TRIGGER users_keep_admin_del BEFORE DELETE ON users FOR EACH ROW
  WHEN (OLD.role = 'admin' AND OLD.is_active)
  EXECUTE FUNCTION trg_keep_one_admin();

-- ---------------------------------------------------------------------
-- 8. TENANT FUNCTIONS (SECURITY INVOKER => RLS in par bhi lagti hai)
-- ---------------------------------------------------------------------
CREATE FUNCTION log_event(p_ticket bigint, p_actor bigint, p_type event_type, p_payload jsonb DEFAULT '{}')
RETURNS void LANGUAGE sql AS $$
  INSERT INTO ticket_events (org_id, ticket_id, actor_id, event_type, payload)
  VALUES (require_org(), p_ticket, p_actor, p_type, COALESCE(p_payload, '{}'));
$$;

CREATE FUNCTION get_priority(p_text text, p_dept int) RETURNS ticket_priority
LANGUAGE sql STABLE AS $$
  SELECT COALESCE(
    (SELECT r.priority FROM priority_rules r
      WHERE r.org_id = app_org_id() AND r.is_active
        AND (r.department_id IS NULL OR r.department_id = p_dept)
        AND lower(p_text) ~ ('\m' || regexp_replace(lower(r.keyword::text), '([^[:alnum:][:space:]])', '\\\1', 'g') || '\M')
      ORDER BY r.priority LIMIT 1),
    (SELECT d.default_priority FROM departments d WHERE d.id = p_dept AND d.org_id = app_org_id()),
    'P3'::ticket_priority);
$$;

CREATE FUNCTION pick_employee(p_dept int) RETURNS bigint
LANGUAGE sql AS $$
  SELECT u.id
    FROM users u
    CROSS JOIN LATERAL (
      SELECT COALESCE(SUM(ticket_weight(t.priority)), 0) AS load
        FROM tickets t
       WHERE t.assigned_to = u.id AND t.org_id = u.org_id AND t.status IN ('assigned', 'in_progress')) l
    CROSS JOIN LATERAL (
      SELECT MAX(a.created_at) AS last_at
        FROM ticket_assignments a WHERE a.to_user_id = u.id AND a.org_id = u.org_id) la
   WHERE u.org_id = app_org_id() AND u.role = 'employee' AND u.is_active AND u.department_id = p_dept
   ORDER BY l.load, la.last_at NULLS FIRST, u.id
   LIMIT 1;
$$;

CREATE FUNCTION create_employee(p_by bigint, p_name text, p_email citext, p_password_hash text,
                                p_post text, p_department_id int)
RETURNS bigint LANGUAGE plpgsql SET search_path = public, pg_temp SET lock_timeout = '5s' AS $$
DECLARE v_org bigint := require_org(); v_id bigint;
BEGIN
  IF NOT is_org_admin(p_by) THEN RAISE EXCEPTION 'only an active admin can add employees' USING ERRCODE = 'TK004'; END IF;
  INSERT INTO users (org_id, name, email, password_hash, role, post, department_id, must_change_password,
                     email_verified_at, created_by)
  VALUES (v_org, p_name, p_email, p_password_hash, 'employee', p_post, p_department_id, TRUE, now(), p_by)
  RETURNING id INTO v_id;
  RETURN v_id;
END $$;

CREATE FUNCTION add_mailbox(p_by bigint, p_email citext, p_imap_host text, p_imap_port int,
                            p_imap_username text, p_ciphertext bytea, p_key_version smallint DEFAULT 1)
RETURNS bigint LANGUAGE plpgsql SET search_path = public, pg_temp SET lock_timeout = '5s' AS $$
DECLARE v_org bigint := require_org(); v_id bigint;
BEGIN
  IF NOT is_org_admin(p_by) THEN RAISE EXCEPTION 'only an active admin can add mailboxes' USING ERRCODE = 'TK004'; END IF;
  INSERT INTO mailboxes (org_id, email, imap_host, imap_port, imap_username, password_ciphertext, key_version, created_by)
  VALUES (v_org, p_email, p_imap_host, p_imap_port, p_imap_username, p_ciphertext, p_key_version, p_by)
  RETURNING id INTO v_id;
  RETURN v_id;
END $$;

CREATE FUNCTION assign_ticket(p_ticket bigint, p_to bigint, p_by bigint,
                              p_reason assignment_reason, p_expected_version int DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SET search_path = public, pg_temp SET lock_timeout = '5s' AS $$
DECLARE v_org bigint := require_org(); t tickets%ROWTYPE;
BEGIN
  IF p_reason IN ('manager_reassign', 'user_deactivated') AND NOT is_org_admin(p_by) THEN
    RAISE EXCEPTION 'only an active admin can reassign' USING ERRCODE = 'TK004';
  END IF;
  SELECT * INTO t FROM tickets WHERE id = p_ticket AND org_id = v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'ticket % not found', p_ticket USING ERRCODE = 'TK006'; END IF;
  IF p_expected_version IS NOT NULL AND t.version <> p_expected_version THEN
    RAISE EXCEPTION 'ticket % changed since you loaded it (stale version)', p_ticket USING ERRCODE = 'TK001';
  END IF;
  IF t.status IN ('solved', 'grouped') THEN
    RAISE EXCEPTION 'ticket % is % and cannot be assigned', p_ticket, t.status USING ERRCODE = 'TK002';
  END IF;
  PERFORM 1 FROM users WHERE id = p_to AND org_id = v_org AND role = 'employee' AND is_active;
  IF NOT FOUND THEN RAISE EXCEPTION 'user % is not an active employee of this org', p_to USING ERRCODE = 'TK003'; END IF;
  IF t.assigned_to IS NOT DISTINCT FROM p_to THEN RETURN; END IF;

  UPDATE tickets SET assigned_to = p_to, assigned_at = now(), status = 'assigned', opened_at = NULL
   WHERE id = p_ticket AND org_id = v_org;
  INSERT INTO ticket_assignments (org_id, ticket_id, from_user_id, to_user_id, assigned_by, reason)
  VALUES (v_org, p_ticket, t.assigned_to, p_to, p_by, p_reason);
  PERFORM log_event(p_ticket, p_by,
    CASE WHEN p_reason = 'auto' THEN 'assigned' ELSE 'reassigned' END::event_type,
    jsonb_build_object('from', t.assigned_to, 'to', p_to, 'reason', p_reason));
END $$;

CREATE FUNCTION route_ticket(p_ticket bigint) RETURNS bigint
LANGUAGE plpgsql SET search_path = public, pg_temp SET lock_timeout = '5s' AS $$
DECLARE v_org bigint := require_org(); v_dept int; v_user bigint;
BEGIN
  SELECT department_id INTO v_dept FROM tickets WHERE id = p_ticket AND org_id = v_org;
  IF NOT FOUND THEN RAISE EXCEPTION 'ticket % not found', p_ticket USING ERRCODE = 'TK006'; END IF;
  PERFORM lock_dept(v_org, v_dept);
  v_user := pick_employee(v_dept);
  IF v_user IS NULL THEN
    PERFORM log_event(p_ticket, NULL, 'unassigned', jsonb_build_object('why', 'no active employee in department'));
  ELSE
    PERFORM assign_ticket(p_ticket, v_user, NULL, 'auto');
  END IF;
  RETURN v_user;
END $$;

CREATE FUNCTION route_unassigned(p_dept int) RETURNS int
LANGUAGE plpgsql SET search_path = public, pg_temp SET lock_timeout = '5s' AS $$
DECLARE v_org bigint := require_org(); r record; v_user bigint; n int := 0;
BEGIN
  PERFORM lock_dept(v_org, p_dept);
  FOR r IN SELECT id FROM tickets WHERE org_id = v_org AND department_id = p_dept AND status = 'unassigned'
            ORDER BY created_at, id FOR UPDATE LOOP
    v_user := pick_employee(p_dept);
    EXIT WHEN v_user IS NULL;
    PERFORM assign_ticket(r.id, v_user, NULL, 'auto');
    n := n + 1;
  END LOOP;
  RETURN n;
END $$;

CREATE FUNCTION ingest_email(
  p_mailbox_id bigint, p_message_id text, p_in_reply_to text, p_from_email citext, p_from_name text,
  p_subject text, p_body_raw text, p_body_clean text, p_received_at timestamptz,
  p_department_id int, p_confidence real, p_model_version_id int, p_embedding vector DEFAULT NULL)
RETURNS TABLE (out_ticket_id bigint, out_outcome text)
LANGUAGE plpgsql SET search_path = public, pg_temp SET lock_timeout = '5s' AS $$
DECLARE v_org bigint := require_org(); v_ticket bigint; v_prio ticket_priority;
BEGIN
  PERFORM lock_message(v_org, p_message_id);

  SELECT m.ticket_id INTO v_ticket FROM ticket_messages m
   WHERE m.org_id = v_org AND m.message_id = p_message_id;
  IF FOUND THEN out_ticket_id := v_ticket; out_outcome := 'duplicate'; RETURN NEXT; RETURN; END IF;

  IF p_in_reply_to IS NOT NULL THEN
    SELECT t.id INTO v_ticket
      FROM ticket_messages m JOIN tickets t ON t.org_id = m.org_id AND t.id = m.ticket_id
     WHERE m.org_id = v_org AND m.message_id = p_in_reply_to AND t.status <> 'solved';
  END IF;
  IF v_ticket IS NULL THEN
    SELECT t.id INTO v_ticket FROM tickets t
     WHERE t.org_id = v_org AND t.sender_email = p_from_email AND t.status <> 'solved'
       AND t.created_at > now() - interval '24 hours'
     ORDER BY t.created_at DESC LIMIT 1;
  END IF;

  IF v_ticket IS NOT NULL THEN
    INSERT INTO ticket_messages (org_id, ticket_id, message_id, in_reply_to, from_email, subject, body_raw, body_clean, received_at)
    VALUES (v_org, v_ticket, p_message_id, p_in_reply_to, p_from_email, p_subject, p_body_raw, p_body_clean, p_received_at);
    PERFORM log_event(v_ticket, NULL, 'message_added', jsonb_build_object('message_id', p_message_id));
    out_ticket_id := v_ticket; out_outcome := 'appended'; RETURN NEXT; RETURN;
  END IF;

  v_prio := get_priority(coalesce(p_subject, '') || ' ' || p_body_clean, p_department_id);
  INSERT INTO tickets (org_id, mailbox_id, sender_email, sender_name, subject, embedding, department_id,
                       predicted_department_id, confidence, model_version_id, needs_review, priority)
  VALUES (v_org, p_mailbox_id, p_from_email, p_from_name, coalesce(p_subject, ''), p_embedding, p_department_id,
          p_department_id, p_confidence, p_model_version_id, coalesce(p_confidence < 0.5, FALSE), v_prio)
  RETURNING id INTO v_ticket;
  INSERT INTO ticket_messages (org_id, ticket_id, message_id, in_reply_to, from_email, subject, body_raw, body_clean, received_at)
  VALUES (v_org, v_ticket, p_message_id, p_in_reply_to, p_from_email, p_subject, p_body_raw, p_body_clean, p_received_at);
  PERFORM log_event(v_ticket, NULL, 'created', jsonb_build_object('priority', v_prio, 'confidence', p_confidence));
  IF coalesce(p_confidence < 0.5, FALSE) THEN
    PERFORM log_event(v_ticket, NULL, 'flagged_review', jsonb_build_object('confidence', p_confidence));
  END IF;
  PERFORM route_ticket(v_ticket);
  out_ticket_id := v_ticket; out_outcome := 'created'; RETURN NEXT;
END $$;

CREATE FUNCTION set_ticket_status(p_ticket bigint, p_new ticket_status, p_actor bigint)
RETURNS void LANGUAGE plpgsql SET search_path = public, pg_temp SET lock_timeout = '5s' AS $$
DECLARE v_org bigint := require_org(); t tickets%ROWTYPE; v_role user_role;
BEGIN
  SELECT role INTO v_role FROM users WHERE id = p_actor AND org_id = v_org AND is_active;
  IF NOT FOUND THEN RAISE EXCEPTION 'actor % invalid', p_actor USING ERRCODE = 'TK006'; END IF;
  SELECT * INTO t FROM tickets WHERE id = p_ticket AND org_id = v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'ticket % not found', p_ticket USING ERRCODE = 'TK006'; END IF;
  IF v_role = 'employee' AND t.assigned_to IS DISTINCT FROM p_actor THEN
    RAISE EXCEPTION 'ticket % is not assigned to you', p_ticket USING ERRCODE = 'TK004';
  END IF;
  IF NOT ((t.status = 'assigned'    AND p_new IN ('in_progress', 'solved'))
       OR (t.status = 'in_progress' AND p_new = 'solved')) THEN
    RAISE EXCEPTION 'invalid transition % -> %', t.status, p_new USING ERRCODE = 'TK005';
  END IF;
  UPDATE tickets
     SET status = p_new, opened_at = COALESCE(opened_at, now()),
         solved_at = CASE WHEN p_new = 'solved' THEN now() END
   WHERE id = p_ticket AND org_id = v_org;
  PERFORM log_event(p_ticket, p_actor, 'status_changed', jsonb_build_object('from', t.status, 'to', p_new));
END $$;

CREATE FUNCTION transfer_department(p_ticket bigint, p_new_dept int, p_actor bigint)
RETURNS bigint LANGUAGE plpgsql SET search_path = public, pg_temp SET lock_timeout = '5s' AS $$
DECLARE v_org bigint := require_org(); t tickets%ROWTYPE; v_role user_role; v_user bigint;
BEGIN
  SELECT role INTO v_role FROM users WHERE id = p_actor AND org_id = v_org AND is_active;
  IF NOT FOUND THEN RAISE EXCEPTION 'actor % invalid', p_actor USING ERRCODE = 'TK006'; END IF;
  PERFORM 1 FROM departments WHERE id = p_new_dept AND org_id = v_org AND is_active;
  IF NOT FOUND THEN RAISE EXCEPTION 'department % invalid', p_new_dept USING ERRCODE = 'TK006'; END IF;

  PERFORM lock_dept(v_org, p_new_dept);
  SELECT * INTO t FROM tickets WHERE id = p_ticket AND org_id = v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'ticket % not found', p_ticket USING ERRCODE = 'TK006'; END IF;
  IF v_role = 'employee' AND t.assigned_to IS DISTINCT FROM p_actor THEN
    RAISE EXCEPTION 'ticket % is not assigned to you', p_ticket USING ERRCODE = 'TK004';
  END IF;
  IF t.status NOT IN ('unassigned', 'assigned', 'in_progress') OR t.department_id = p_new_dept THEN
    RAISE EXCEPTION 'ticket % cannot be transferred', p_ticket USING ERRCODE = 'TK002';
  END IF;

  INSERT INTO department_corrections (org_id, ticket_id, predicted_department_id, corrected_department_id, corrected_by)
  VALUES (v_org, p_ticket, t.predicted_department_id, p_new_dept, p_actor);
  IF t.assigned_to IS NOT NULL THEN
    INSERT INTO ticket_assignments (org_id, ticket_id, from_user_id, to_user_id, assigned_by, reason)
    VALUES (v_org, p_ticket, t.assigned_to, NULL, p_actor, 'dept_transfer');
  END IF;
  UPDATE tickets SET department_id = p_new_dept, status = 'unassigned',
         assigned_to = NULL, assigned_at = NULL, opened_at = NULL
   WHERE id = p_ticket AND org_id = v_org;
  PERFORM log_event(p_ticket, p_actor, 'transferred', jsonb_build_object('from', t.department_id, 'to', p_new_dept));
  v_user := pick_employee(p_new_dept);
  IF v_user IS NOT NULL THEN PERFORM assign_ticket(p_ticket, v_user, NULL, 'auto'); END IF;
  RETURN v_user;
END $$;

CREATE FUNCTION deactivate_user(p_user bigint, p_by bigint) RETURNS int
LANGUAGE plpgsql SET search_path = public, pg_temp SET lock_timeout = '5s' AS $$
DECLARE v_org bigint := require_org(); v_dept int; r record; v_to bigint; n int := 0;
BEGIN
  IF NOT is_org_admin(p_by) THEN RAISE EXCEPTION 'only an active admin can deactivate employees' USING ERRCODE = 'TK004'; END IF;
  SELECT department_id INTO v_dept FROM users WHERE id = p_user AND org_id = v_org AND role = 'employee';
  IF NOT FOUND THEN RAISE EXCEPTION 'employee % not found', p_user USING ERRCODE = 'TK006'; END IF;
  PERFORM lock_dept(v_org, v_dept);
  UPDATE users SET is_active = FALSE, availability = 'offline' WHERE id = p_user AND org_id = v_org;
  FOR r IN SELECT id FROM tickets WHERE org_id = v_org AND assigned_to = p_user AND status IN ('assigned', 'in_progress')
            ORDER BY id FOR UPDATE LOOP
    v_to := pick_employee(v_dept);
    IF v_to IS NULL THEN
      UPDATE tickets SET status = 'unassigned', assigned_to = NULL, assigned_at = NULL, opened_at = NULL
       WHERE id = r.id AND org_id = v_org;
      INSERT INTO ticket_assignments (org_id, ticket_id, from_user_id, to_user_id, assigned_by, reason)
      VALUES (v_org, r.id, p_user, NULL, p_by, 'user_deactivated');
      PERFORM log_event(r.id, p_by, 'unassigned', jsonb_build_object('why', 'employee deactivated'));
    ELSE
      PERFORM assign_ticket(r.id, v_to, p_by, 'user_deactivated');
    END IF;
    n := n + 1;
  END LOOP;
  RETURN n;
END $$;

CREATE FUNCTION find_similar_recent(p_ticket bigint, p_window interval DEFAULT '10 minutes',
                                    p_threshold real DEFAULT 0.80)
RETURNS TABLE (similar_id bigint) LANGUAGE sql STABLE AS $$
  SELECT t2.id
    FROM tickets t1
    JOIN tickets t2 ON t2.org_id = t1.org_id AND t2.id <> t1.id
   WHERE t1.id = p_ticket AND t1.org_id = app_org_id() AND t1.embedding IS NOT NULL
     AND t2.created_at >= now() - p_window
     AND t2.status <> 'solved'
     AND t2.embedding IS NOT NULL
     AND (t2.embedding <=> t1.embedding) <= (1 - p_threshold);
$$;

CREATE FUNCTION detect_outage(p_ticket bigint, p_window interval DEFAULT '10 minutes',
                              p_threshold real DEFAULT 0.80, p_min_count int DEFAULT 10)
RETURNS bigint LANGUAGE plpgsql SET search_path = public, pg_temp SET lock_timeout = '5s' AS $$
DECLARE v_org bigint := require_org(); v_dept int; v_subject text; v_ids bigint[]; v_inc bigint;
BEGIN
  SELECT department_id, subject INTO v_dept, v_subject FROM tickets WHERE id = p_ticket AND org_id = v_org;
  IF NOT FOUND THEN RAISE EXCEPTION 'ticket % not found', p_ticket USING ERRCODE = 'TK006'; END IF;
  PERFORM lock_dept(v_org, v_dept);

  SELECT array_agg(similar_id) INTO v_ids FROM find_similar_recent(p_ticket, p_window, p_threshold);
  v_ids := coalesce(v_ids, '{}') || p_ticket;
  IF cardinality(v_ids) < p_min_count THEN RETURN NULL; END IF;

  SELECT i.id INTO v_inc
    FROM tickets t JOIN incidents i ON i.org_id = t.org_id AND i.id = t.incident_id
   WHERE t.org_id = v_org AND t.id = ANY (v_ids) AND i.status <> 'resolved'
   ORDER BY i.id LIMIT 1;
  IF v_inc IS NULL THEN
    INSERT INTO incidents (org_id, title, department_id)
    VALUES (v_org, left('Outage: ' || coalesce(nullif(v_subject, ''), 'similar complaints'), 200), v_dept)
    RETURNING id INTO v_inc;
  ELSE
    PERFORM 1 FROM incidents WHERE id = v_inc AND org_id = v_org FOR UPDATE;
  END IF;

  PERFORM 1 FROM tickets WHERE org_id = v_org AND id = ANY (v_ids) ORDER BY id FOR UPDATE;

  INSERT INTO ticket_assignments (org_id, ticket_id, from_user_id, to_user_id, assigned_by, reason)
  SELECT v_org, id, assigned_to, NULL, NULL, 'incident_grouped'
    FROM tickets WHERE org_id = v_org AND id = ANY (v_ids) AND status = 'assigned';
  INSERT INTO ticket_events (org_id, ticket_id, event_type, payload)
  SELECT v_org, id, 'grouped', jsonb_build_object('incident_id', v_inc)
    FROM tickets WHERE org_id = v_org AND id = ANY (v_ids) AND status IN ('unassigned', 'assigned');
  UPDATE tickets
     SET status = 'grouped', assigned_to = NULL, assigned_at = NULL, opened_at = NULL, incident_id = v_inc
   WHERE org_id = v_org AND id = ANY (v_ids) AND status IN ('unassigned', 'assigned');
  UPDATE tickets SET incident_id = v_inc
   WHERE org_id = v_org AND id = ANY (v_ids) AND status = 'in_progress' AND incident_id IS NULL;
  RETURN v_inc;
END $$;

CREATE FUNCTION resolve_incident(p_incident bigint, p_by bigint) RETURNS int
LANGUAGE plpgsql SET search_path = public, pg_temp SET lock_timeout = '5s' AS $$
DECLARE v_org bigint := require_org(); n int;
BEGIN
  IF NOT is_org_admin(p_by) THEN RAISE EXCEPTION 'only an active admin can resolve incidents' USING ERRCODE = 'TK004'; END IF;
  PERFORM 1 FROM incidents WHERE id = p_incident AND org_id = v_org AND status <> 'resolved' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'incident % not found or already resolved', p_incident USING ERRCODE = 'TK006'; END IF;
  PERFORM 1 FROM tickets WHERE org_id = v_org AND incident_id = p_incident AND status = 'grouped' ORDER BY id FOR UPDATE;
  INSERT INTO ticket_events (org_id, ticket_id, actor_id, event_type, payload)
  SELECT v_org, id, p_by, 'incident_resolved', jsonb_build_object('incident_id', p_incident)
    FROM tickets WHERE org_id = v_org AND incident_id = p_incident AND status = 'grouped';
  UPDATE tickets SET status = 'solved', solved_at = now()
   WHERE org_id = v_org AND incident_id = p_incident AND status = 'grouped';
  GET DIAGNOSTICS n = ROW_COUNT;
  UPDATE incidents SET status = 'resolved', resolved_at = now(), resolved_by = p_by
   WHERE id = p_incident AND org_id = v_org;
  RETURN n;
END $$;

-- ---------------------------------------------------------------------
-- 9. VIEWS (security_invoker: caller ki RLS lagti hai, owner ki nahi)
-- ---------------------------------------------------------------------
CREATE VIEW v_employee_load WITH (security_invoker = true) AS
SELECT u.org_id, u.id, u.name, u.post, u.department_id, u.availability,
       COALESCE(p.pending, 0) AS pending,
       COALESCE(p.load, 0)    AS load_points,
       COALESCE(d.done, 0)    AS done,
       CASE WHEN u.availability = 'offline' AND COALESCE(p.pending, 0) > 0 THEN 'orange'
            WHEN u.availability = 'offline' THEN 'grey'
            ELSE 'normal' END AS card_state
  FROM users u
  LEFT JOIN LATERAL (SELECT count(*) AS pending, sum(ticket_weight(t.priority)) AS load
                       FROM tickets t WHERE t.assigned_to = u.id AND t.status IN ('assigned', 'in_progress')) p ON TRUE
  LEFT JOIN LATERAL (SELECT count(*) AS done
                       FROM tickets t WHERE t.assigned_to = u.id AND t.status = 'solved') d ON TRUE
 WHERE u.role = 'employee' AND u.is_active;

CREATE VIEW v_unattended_tickets WITH (security_invoker = true) AS
SELECT t.org_id, t.id, t.created_at, t.sender_email, t.subject, t.department_id, t.priority, t.status,
       t.assigned_to, u.name AS assignee_name, t.version,
       CASE WHEN t.status = 'unassigned' THEN 'no_employee' ELSE 'employee_offline' END AS reason
  FROM tickets t LEFT JOIN users u ON u.org_id = t.org_id AND u.id = t.assigned_to
 WHERE t.status = 'unassigned'
    OR (t.status = 'assigned' AND t.opened_at IS NULL AND u.availability = 'offline');

CREATE VIEW v_master_feed WITH (security_invoker = true) AS
SELECT t.org_id, t.id, t.created_at, t.sender_email, t.subject, d.name AS department, t.priority, t.status,
       t.needs_review, t.incident_id, t.assigned_to, u.name AS assignee_name,
       u.availability AS assignee_state, t.version
  FROM tickets t
  JOIN departments d ON d.org_id = t.org_id AND d.id = t.department_id
  LEFT JOIN users u ON u.org_id = t.org_id AND u.id = t.assigned_to;

CREATE VIEW v_manager_summary WITH (security_invoker = true) AS
SELECT count(*)                                              AS total,
       count(*) FILTER (WHERE status = 'solved')             AS done,
       count(*) FILTER (WHERE status IN ('assigned', 'in_progress')) AS pending,
       count(*) FILTER (WHERE status = 'unassigned')         AS unassigned,
       count(*) FILTER (WHERE status = 'grouped')            AS grouped,
       count(*) FILTER (WHERE needs_review AND status <> 'solved') AS needs_review,
       (SELECT count(*) FROM incidents WHERE status <> 'resolved') AS open_incidents
  FROM tickets;

CREATE VIEW v_incident_summary WITH (security_invoker = true) AS
SELECT i.org_id, i.id, i.title, i.status, i.department_id, i.assigned_to, i.created_at, i.resolved_at,
       count(t.id) AS ticket_count
  FROM incidents i LEFT JOIN tickets t ON t.org_id = i.org_id AND t.incident_id = i.id
 GROUP BY i.org_id, i.id;

CREATE VIEW v_dept_all_offline WITH (security_invoker = true) AS
SELECT d.org_id, d.id AS department_id, d.name,
       (SELECT count(*) FROM tickets t WHERE t.org_id = d.org_id AND t.department_id = d.id
           AND t.status = 'assigned' AND t.opened_at IS NULL) AS waiting_tickets
  FROM departments d
 WHERE EXISTS (SELECT 1 FROM users u WHERE u.org_id = d.org_id AND u.department_id = d.id AND u.role = 'employee' AND u.is_active)
   AND NOT EXISTS (SELECT 1 FROM users u WHERE u.org_id = d.org_id AND u.department_id = d.id AND u.role = 'employee'
                   AND u.is_active AND u.availability <> 'offline');

-- ---------------------------------------------------------------------
-- 10. ROW LEVEL SECURITY (ENABLE + FORCE)
-- ---------------------------------------------------------------------
DO $$ DECLARE t text; BEGIN
  FOREACH t IN ARRAY ARRAY['users','departments','priority_rules','mailboxes','email_verification_tokens',
                           'incidents','tickets','ticket_messages','ticket_assignments','ticket_events',
                           'department_corrections','ingestion_failures'] LOOP
    EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('ALTER TABLE %I FORCE ROW LEVEL SECURITY', t);
    EXECUTE format('CREATE POLICY tenant_isolation ON %I USING (org_id = (SELECT app_org_id())) WITH CHECK (org_id = (SELECT app_org_id()))', t);
  END LOOP;
  ALTER TABLE organizations ENABLE ROW LEVEL SECURITY;
  ALTER TABLE organizations FORCE ROW LEVEL SECURITY;
  CREATE POLICY tenant_isolation ON organizations USING (id = (SELECT app_org_id())) WITH CHECK (id = (SELECT app_org_id()));
  FOREACH t IN ARRAY ARRAY['organizations','users','departments','priority_rules','mailboxes','email_verification_tokens'] LOOP
    EXECUTE format('CREATE POLICY platform_all ON %I TO platform_fn USING (true) WITH CHECK (true)', t);
  END LOOP;
END $$;

-- ---------------------------------------------------------------------
-- 11. TABLE / COLUMN / VIEW PRIVILEGES (least privilege)
-- ---------------------------------------------------------------------
GRANT SELECT, INSERT, UPDATE ON organizations, departments, priority_rules, users, mailboxes,
      email_verification_tokens TO platform_fn;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO app_user, worker_user, platform_fn;

-- app_user (API)
GRANT SELECT ON organizations, model_versions TO app_user;
GRANT SELECT, INSERT, UPDATE ON departments, incidents, tickets TO app_user;
GRANT SELECT, INSERT, UPDATE, DELETE ON priority_rules TO app_user;
GRANT SELECT, INSERT ON ticket_messages, ticket_assignments, ticket_events, department_corrections TO app_user;
GRANT SELECT, INSERT, UPDATE ON ingestion_failures TO app_user;
GRANT SELECT (id, org_id, name, email, role, post, department_id, is_active, availability, last_seen_at,
              email_verified_at, must_change_password, token_version, created_by, created_at, updated_at) ON users TO app_user;
GRANT INSERT ON users TO app_user;
GRANT UPDATE (name, post, department_id, availability, last_seen_at, is_active, role,
              must_change_password, token_version, password_hash) ON users TO app_user;
GRANT SELECT (id, org_id, email, display_name, imap_host, imap_port, imap_username, key_version, is_active,
              last_polled_at, last_error, consecutive_failures, created_by, created_at, updated_at) ON mailboxes TO app_user;
GRANT INSERT ON mailboxes TO app_user;
GRANT UPDATE (display_name, imap_host, imap_port, imap_username, password_ciphertext, key_version, is_active) ON mailboxes TO app_user;

-- Dashboard views read access for app_user (RLS still enforced via security_invoker)
GRANT SELECT ON v_employee_load, v_unattended_tickets, v_master_feed,
                v_manager_summary, v_incident_summary, v_dept_all_offline TO app_user;

-- worker_user (Email ingestion pipeline)
GRANT SELECT, INSERT, UPDATE ON incidents, tickets, ingestion_failures TO worker_user;
GRANT SELECT, INSERT ON ticket_messages, ticket_assignments, ticket_events TO worker_user;
GRANT SELECT ON departments, priority_rules, model_versions TO worker_user;
GRANT SELECT (id, org_id, name, email, role, post, department_id, is_active, availability, last_seen_at,
              email_verified_at, must_change_password, created_by, created_at, updated_at) ON users TO worker_user;

-- ---------------------------------------------------------------------
-- 12. FUNCTION PRIVILEGES
-- ---------------------------------------------------------------------
DO $$ DECLARE r record; BEGIN
  FOR r IN SELECT p.oid::regprocedure AS sig, p.proname
             FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE n.nspname = 'public'
              AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e') LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', r.sig);
    IF r.proname IN ('app_org_id','require_org','is_org_admin','ticket_weight','log_event','get_priority','pick_employee',
                     'assign_ticket','route_ticket','route_unassigned','ingest_email','set_ticket_status',
                     'transfer_department','deactivate_user','find_similar_recent','detect_outage','resolve_incident',
                     'create_employee','add_mailbox','lock_dept','lock_message') THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO app_user', r.sig);
    END IF;
    IF r.proname IN ('app_org_id','require_org','is_org_admin','ticket_weight','log_event','get_priority','pick_employee',
                     'assign_ticket','route_ticket','ingest_email','find_similar_recent','detect_outage',
                     'lock_dept','lock_message','claim_mailbox','release_mailbox') THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO worker_user', r.sig);
    END IF;
    IF r.proname IN ('signup_workspace','auth_lookup_user','record_login','verify_email','resend_verification_token') THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO app_user', r.sig);
    END IF;
    IF r.proname = 'app_org_id' THEN EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO platform_fn', r.sig); END IF;
  END LOOP;
END $$;
