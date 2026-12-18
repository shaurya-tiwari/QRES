-- =====================================================================
--  Qres - Email Complaint Triage & Routing | PostgreSQL 15+ (pgvector)
--  Run: psql -v ON_ERROR_STOP=1 -1 -f backend/db/schema.sql
--
--  DESIGN RULES (isi ki wajah se redundancy/deadlock nahi hota)
--  1. Ek fact = ek jagah. Load, ticket_count, done-count STORE nahi hote,
--     hamesha derive hote hain (partial index se fast). Isliye drift nahi.
--  2. Business rules DB ke andar CHECK constraints se enforce hote hain.
--  3. Saari multi-step kaam (ingest, route, reassign, transfer, outage)
--     DB functions mein, ek transaction = ek function call.
--  4. LOCK ORDER (hamesha yahi, kabhi ulta nahi):
--        advisory(2: message_id)  ->  advisory(1: department)
--        ->  incident row  ->  ticket rows (hamesha ORDER BY id)
--     Ek hi order = circular wait impossible = deadlock impossible.
--  5. Transactions chhote; har main function par lock_timeout laga hai.
--  6. GOLDEN RULE:
--     EK TRANSACTION = EK WORKFLOW FUNCTION. Ek hi BEGIN..COMMIT mein
--     assign_ticket() ke baad transfer_department()/route_ticket() mat chalao.
--     App mein SQLSTATE 40P01 (deadlock) / 55P03 (lock timeout) par 2-3 baar
--     backoff ke saath retry karo; sab functions retry-safe hain.
-- =====================================================================

CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS citext;

-- ---------------------------------------------------------------------
-- 1. ENUM TYPES (priority ka order P0 < P1 < P2 < P3, ORDER BY seedha chalta)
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
-- 2. MASTER TABLES
-- ---------------------------------------------------------------------
CREATE TABLE departments (
  id               INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  name             CITEXT NOT NULL UNIQUE,
  default_priority ticket_priority NOT NULL DEFAULT 'P3',
  is_active        BOOLEAN NOT NULL DEFAULT TRUE,
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE users (
  id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  name          TEXT   NOT NULL CHECK (length(btrim(name)) > 0),
  email         CITEXT NOT NULL UNIQUE CHECK (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  password_hash TEXT   NOT NULL,
  role          user_role NOT NULL,
  post          TEXT,
  department_id INT REFERENCES departments(id) ON DELETE RESTRICT,
  is_active     BOOLEAN NOT NULL DEFAULT TRUE,
  availability  availability_state NOT NULL DEFAULT 'offline',
  last_seen_at  TIMESTAMPTZ,
  created_by    BIGINT REFERENCES users(id) ON DELETE RESTRICT,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT employee_needs_department CHECK (role <> 'employee' OR department_id IS NOT NULL)
);
CREATE INDEX users_routing_idx ON users (department_id) WHERE role = 'employee' AND is_active;

CREATE TABLE priority_rules (
  id            INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  keyword       CITEXT NOT NULL CHECK (length(btrim(keyword::text)) > 0),
  department_id INT REFERENCES departments(id) ON DELETE CASCADE,
  priority      ticket_priority NOT NULL,
  is_active     BOOLEAN NOT NULL DEFAULT TRUE
);
CREATE UNIQUE INDEX priority_rules_uq ON priority_rules (keyword, COALESCE(department_id, 0));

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

-- ---------------------------------------------------------------------
-- 3. INCIDENTS (outage)
-- ---------------------------------------------------------------------
CREATE TABLE incidents (
  id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  title         TEXT NOT NULL,
  department_id INT NOT NULL REFERENCES departments(id) ON DELETE RESTRICT,
  status        incident_status NOT NULL DEFAULT 'open',
  assigned_to   BIGINT REFERENCES users(id) ON DELETE RESTRICT,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  resolved_at   TIMESTAMPTZ,
  resolved_by   BIGINT REFERENCES users(id) ON DELETE RESTRICT,
  CONSTRAINT resolved_consistent CHECK ((status = 'resolved') = (resolved_at IS NOT NULL))
);
CREATE INDEX incidents_open_idx ON incidents (department_id, created_at DESC) WHERE status <> 'resolved';

-- ---------------------------------------------------------------------
-- 4. TICKETS & TICKET MESSAGES
-- ---------------------------------------------------------------------
CREATE TABLE tickets (
  id                      BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  sender_email            CITEXT NOT NULL,
  sender_name             TEXT,
  subject                 TEXT NOT NULL DEFAULT '',
  embedding               vector(384),
  department_id           INT NOT NULL REFERENCES departments(id) ON DELETE RESTRICT,
  predicted_department_id INT NOT NULL REFERENCES departments(id) ON DELETE RESTRICT,
  confidence              REAL CHECK (confidence BETWEEN 0 AND 1),
  model_version_id        INT REFERENCES model_versions(id) ON DELETE RESTRICT,
  needs_review            BOOLEAN NOT NULL DEFAULT FALSE,
  priority                ticket_priority NOT NULL,
  status                  ticket_status NOT NULL DEFAULT 'unassigned',
  assigned_to             BIGINT REFERENCES users(id) ON DELETE RESTRICT,
  assigned_at             TIMESTAMPTZ,
  opened_at               TIMESTAMPTZ,
  solved_at               TIMESTAMPTZ,
  incident_id             BIGINT REFERENCES incidents(id) ON DELETE RESTRICT,
  version                 INT NOT NULL DEFAULT 1,
  created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at              TIMESTAMPTZ NOT NULL DEFAULT now(),

  CONSTRAINT status_assignee_consistent CHECK (
        (status IN ('assigned', 'in_progress') AND assigned_to IS NOT NULL)
     OR (status = 'unassigned' AND assigned_to IS NULL)
     OR (status = 'grouped'    AND assigned_to IS NULL AND incident_id IS NOT NULL)
     OR (status = 'solved')),
  CONSTRAINT solved_has_timestamp  CHECK ((status = 'solved') = (solved_at IS NOT NULL)),
  CONSTRAINT in_progress_is_opened CHECK (status <> 'in_progress' OR opened_at IS NOT NULL)
);
CREATE INDEX tickets_open_by_assignee_idx ON tickets (assigned_to) INCLUDE (priority)
  WHERE status IN ('assigned', 'in_progress');
CREATE INDEX tickets_done_by_assignee_idx ON tickets (assigned_to) WHERE status = 'solved';
CREATE INDEX tickets_dept_status_idx      ON tickets (department_id, status);
CREATE INDEX tickets_feed_idx             ON tickets (created_at DESC, id DESC);
CREATE INDEX tickets_sender_open_idx      ON tickets (sender_email, created_at DESC) WHERE status <> 'solved';
CREATE INDEX tickets_unassigned_idx       ON tickets (department_id, created_at) WHERE status = 'unassigned';
CREATE INDEX tickets_incident_idx         ON tickets (incident_id) WHERE incident_id IS NOT NULL;
CREATE INDEX tickets_review_idx           ON tickets (created_at DESC) WHERE needs_review;

CREATE TABLE ticket_messages (
  id          BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  ticket_id   BIGINT NOT NULL REFERENCES tickets(id) ON DELETE RESTRICT,
  message_id  TEXT   NOT NULL UNIQUE,
  in_reply_to TEXT,
  direction   message_direction NOT NULL DEFAULT 'inbound',
  from_email  CITEXT NOT NULL,
  subject     TEXT,
  body_raw    TEXT NOT NULL,
  body_clean  TEXT NOT NULL,
  received_at TIMESTAMPTZ NOT NULL,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX ticket_messages_ticket_idx ON ticket_messages (ticket_id, received_at);

-- ---------------------------------------------------------------------
-- 5. HISTORY (append-only) & FEEDBACK & DLQ
-- ---------------------------------------------------------------------
CREATE TABLE ticket_assignments (
  id           BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  ticket_id    BIGINT NOT NULL REFERENCES tickets(id) ON DELETE RESTRICT,
  from_user_id BIGINT REFERENCES users(id) ON DELETE RESTRICT,
  to_user_id   BIGINT REFERENCES users(id) ON DELETE RESTRICT,
  assigned_by  BIGINT REFERENCES users(id) ON DELETE RESTRICT,
  reason       assignment_reason NOT NULL,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX ticket_assignments_ticket_idx ON ticket_assignments (ticket_id, created_at);
CREATE INDEX ticket_assignments_to_user_idx ON ticket_assignments (to_user_id, created_at DESC);

CREATE TABLE ticket_events (
  id         BIGINT GENERATED ALWAYS AS IDENTITY,
  ticket_id  BIGINT NOT NULL REFERENCES tickets(id) ON DELETE RESTRICT,
  actor_id   BIGINT REFERENCES users(id) ON DELETE RESTRICT,
  event_type event_type NOT NULL,
  payload    JSONB NOT NULL DEFAULT '{}',
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (id, created_at)
) PARTITION BY RANGE (created_at);
CREATE INDEX ticket_events_ticket_idx ON ticket_events (ticket_id, created_at);

CREATE TABLE ticket_events_default PARTITION OF ticket_events DEFAULT;

CREATE FUNCTION create_events_partition(p_month date) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE v_start date := date_trunc('month', p_month)::date;
BEGIN
  EXECUTE format('CREATE TABLE IF NOT EXISTS %I PARTITION OF ticket_events FOR VALUES FROM (%L) TO (%L)',
                 'ticket_events_' || to_char(v_start, 'YYYY_MM'), v_start, (v_start + interval '1 month')::date);
END $$;
SELECT create_events_partition(date_trunc('month', now())::date);
SELECT create_events_partition((date_trunc('month', now()) + interval '1 month')::date);

CREATE TABLE department_corrections (
  id                      BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  ticket_id               BIGINT NOT NULL REFERENCES tickets(id) ON DELETE RESTRICT,
  predicted_department_id INT NOT NULL REFERENCES departments(id) ON DELETE RESTRICT,
  corrected_department_id INT NOT NULL REFERENCES departments(id) ON DELETE RESTRICT,
  corrected_by            BIGINT NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  used_in_model_id        INT REFERENCES model_versions(id) ON DELETE RESTRICT,
  created_at              TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX corrections_unused_idx ON department_corrections (created_at) WHERE used_in_model_id IS NULL;

CREATE TABLE ingestion_failures (
  id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  message_id      TEXT,
  error           TEXT NOT NULL,
  raw_payload     TEXT,
  attempts        INT NOT NULL DEFAULT 1,
  first_failed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  last_failed_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  resolved_at     TIMESTAMPTZ
);
CREATE UNIQUE INDEX ingestion_failures_open_uq ON ingestion_failures (message_id)
  WHERE resolved_at IS NULL AND message_id IS NOT NULL;

-- ---------------------------------------------------------------------
-- 6. TRIGGERS
-- ---------------------------------------------------------------------
CREATE FUNCTION trg_touch() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END $$;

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
BEGIN
  RAISE EXCEPTION '% is append-only', TG_TABLE_NAME USING ERRCODE = 'TK009';
END $$;

CREATE TRIGGER users_touch   BEFORE UPDATE ON users   FOR EACH ROW EXECUTE FUNCTION trg_touch();
CREATE TRIGGER tickets_touch BEFORE UPDATE ON tickets FOR EACH ROW EXECUTE FUNCTION trg_ticket_touch();
CREATE TRIGGER events_immutable BEFORE UPDATE OR DELETE ON ticket_events
  FOR EACH ROW EXECUTE FUNCTION trg_append_only();
CREATE TRIGGER assignments_immutable BEFORE UPDATE OR DELETE ON ticket_assignments
  FOR EACH ROW EXECUTE FUNCTION trg_append_only();
CREATE TRIGGER messages_immutable BEFORE UPDATE OR DELETE ON ticket_messages
  FOR EACH ROW EXECUTE FUNCTION trg_append_only();

-- ---------------------------------------------------------------------
-- 7. HELPER FUNCTIONS
-- ---------------------------------------------------------------------
CREATE FUNCTION ticket_weight(p ticket_priority) RETURNS int
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
  SELECT CASE p WHEN 'P0' THEN 5 WHEN 'P1' THEN 3 WHEN 'P2' THEN 2 ELSE 1 END
$$;

CREATE FUNCTION log_event(p_ticket bigint, p_actor bigint, p_type event_type, p_payload jsonb DEFAULT '{}')
RETURNS void LANGUAGE sql AS $$
  INSERT INTO ticket_events (ticket_id, actor_id, event_type, payload)
  VALUES (p_ticket, p_actor, p_type, COALESCE(p_payload, '{}'));
$$;

CREATE FUNCTION get_priority(p_text text, p_dept int) RETURNS ticket_priority
LANGUAGE sql STABLE AS $$
  SELECT COALESCE(
    (SELECT r.priority
       FROM priority_rules r
      WHERE r.is_active
        AND (r.department_id IS NULL OR r.department_id = p_dept)
        AND lower(p_text) ~ ('\m' || regexp_replace(lower(r.keyword::text), '([^[:alnum:][:space:]])', '\\\1', 'g') || '\M')
      ORDER BY r.priority
      LIMIT 1),
    (SELECT d.default_priority FROM departments d WHERE d.id = p_dept),
    'P3'::ticket_priority);
$$;

CREATE FUNCTION pick_employee(p_dept int) RETURNS bigint
LANGUAGE sql AS $$
  SELECT u.id
    FROM users u
    CROSS JOIN LATERAL (
      SELECT COALESCE(SUM(ticket_weight(t.priority)), 0) AS load
        FROM tickets t
       WHERE t.assigned_to = u.id AND t.status IN ('assigned', 'in_progress')) l
    CROSS JOIN LATERAL (
      SELECT MAX(a.created_at) AS last_at
        FROM ticket_assignments a WHERE a.to_user_id = u.id) la
   WHERE u.role = 'employee' AND u.is_active AND u.department_id = p_dept
   ORDER BY l.load, la.last_at NULLS FIRST, u.id
   LIMIT 1;
$$;

-- ---------------------------------------------------------------------
-- 8. WORKFLOW FUNCTIONS (ek transaction = ek workflow function)
-- ---------------------------------------------------------------------
CREATE FUNCTION assign_ticket(p_ticket bigint, p_to bigint, p_by bigint,
                              p_reason assignment_reason, p_expected_version int DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SET lock_timeout = '5s' AS $$
DECLARE t tickets%ROWTYPE;
BEGIN
  SELECT * INTO t FROM tickets WHERE id = p_ticket FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'ticket % not found', p_ticket USING ERRCODE = 'TK006'; END IF;
  IF p_expected_version IS NOT NULL AND t.version <> p_expected_version THEN
    RAISE EXCEPTION 'ticket % changed since you loaded it (stale version)', p_ticket USING ERRCODE = 'TK001';
  END IF;
  IF t.status IN ('solved', 'grouped') THEN
    RAISE EXCEPTION 'ticket % is % and cannot be assigned', p_ticket, t.status USING ERRCODE = 'TK002';
  END IF;
  PERFORM 1 FROM users WHERE id = p_to AND role = 'employee' AND is_active;
  IF NOT FOUND THEN RAISE EXCEPTION 'user % is not an active employee', p_to USING ERRCODE = 'TK003'; END IF;
  IF t.assigned_to IS NOT DISTINCT FROM p_to THEN RETURN; END IF;

  UPDATE tickets
     SET assigned_to = p_to, assigned_at = now(), status = 'assigned', opened_at = NULL
   WHERE id = p_ticket;
  INSERT INTO ticket_assignments (ticket_id, from_user_id, to_user_id, assigned_by, reason)
  VALUES (p_ticket, t.assigned_to, p_to, p_by, p_reason);
  PERFORM log_event(p_ticket, p_by,
    CASE WHEN p_reason = 'auto' THEN 'assigned' ELSE 'reassigned' END::event_type,
    jsonb_build_object('from', t.assigned_to, 'to', p_to, 'reason', p_reason));
END $$;

CREATE FUNCTION route_ticket(p_ticket bigint) RETURNS bigint
LANGUAGE plpgsql SET lock_timeout = '5s' AS $$
DECLARE v_dept int; v_user bigint;
BEGIN
  SELECT department_id INTO v_dept FROM tickets WHERE id = p_ticket;
  IF NOT FOUND THEN RAISE EXCEPTION 'ticket % not found', p_ticket USING ERRCODE = 'TK006'; END IF;
  PERFORM pg_advisory_xact_lock(1, v_dept);
  v_user := pick_employee(v_dept);
  IF v_user IS NULL THEN
    PERFORM log_event(p_ticket, NULL, 'unassigned', jsonb_build_object('why', 'no active employee in department'));
  ELSE
    PERFORM assign_ticket(p_ticket, v_user, NULL, 'auto');
  END IF;
  RETURN v_user;
END $$;

CREATE FUNCTION route_unassigned(p_dept int) RETURNS int
LANGUAGE plpgsql SET lock_timeout = '5s' AS $$
DECLARE r record; v_user bigint; n int := 0;
BEGIN
  PERFORM pg_advisory_xact_lock(1, p_dept);
  FOR r IN SELECT id FROM tickets WHERE department_id = p_dept AND status = 'unassigned'
            ORDER BY created_at, id FOR UPDATE LOOP
    v_user := pick_employee(v_dept);
    EXIT WHEN v_user IS NULL;
    PERFORM assign_ticket(r.id, v_user, NULL, 'auto');
    n := n + 1;
  END LOOP;
  RETURN n;
END $$;

CREATE FUNCTION ingest_email(
  p_message_id text, p_in_reply_to text, p_from_email citext, p_from_name text,
  p_subject text, p_body_raw text, p_body_clean text, p_received_at timestamptz,
  p_department_id int, p_confidence real, p_model_version_id int, p_embedding vector DEFAULT NULL)
RETURNS TABLE (out_ticket_id bigint, out_outcome text)
LANGUAGE plpgsql SET lock_timeout = '5s' AS $$
DECLARE v_ticket bigint; v_prio ticket_priority;
BEGIN
  PERFORM pg_advisory_xact_lock(2, hashtext(p_message_id));

  SELECT m.ticket_id INTO v_ticket FROM ticket_messages m WHERE m.message_id = p_message_id;
  IF FOUND THEN
    out_ticket_id := v_ticket; out_outcome := 'duplicate'; RETURN NEXT; RETURN;
  END IF;

  IF p_in_reply_to IS NOT NULL THEN
    SELECT t.id INTO v_ticket
      FROM ticket_messages m JOIN tickets t ON t.id = m.ticket_id
     WHERE m.message_id = p_in_reply_to AND t.status <> 'solved';
  END IF;
  IF v_ticket IS NULL THEN
    SELECT t.id INTO v_ticket FROM tickets t
     WHERE t.sender_email = p_from_email AND t.status <> 'solved'
       AND t.created_at > now() - interval '24 hours'
     ORDER BY t.created_at DESC LIMIT 1;
  END IF;

  IF v_ticket IS NOT NULL THEN
    INSERT INTO ticket_messages (ticket_id, message_id, in_reply_to, from_email, subject, body_raw, body_clean, received_at)
    VALUES (v_ticket, p_message_id, p_in_reply_to, p_from_email, p_subject, p_body_raw, p_body_clean, p_received_at);
    PERFORM log_event(v_ticket, NULL, 'message_added', jsonb_build_object('message_id', p_message_id));
    out_ticket_id := v_ticket; out_outcome := 'appended'; RETURN NEXT; RETURN;
  END IF;

  v_prio := get_priority(coalesce(p_subject, '') || ' ' || p_body_clean, p_department_id);
  INSERT INTO tickets (sender_email, sender_name, subject, embedding, department_id, predicted_department_id,
                       confidence, model_version_id, needs_review, priority)
  VALUES (p_from_email, p_from_name, coalesce(p_subject, ''), p_embedding, p_department_id, p_department_id,
          p_confidence, p_model_version_id, coalesce(p_confidence < 0.5, FALSE), v_prio)
  RETURNING id INTO v_ticket;
  INSERT INTO ticket_messages (ticket_id, message_id, in_reply_to, from_email, subject, body_raw, body_clean, received_at)
  VALUES (v_ticket, p_message_id, p_in_reply_to, p_from_email, p_subject, p_body_raw, p_body_clean, p_received_at);
  PERFORM log_event(v_ticket, NULL, 'created',
                    jsonb_build_object('priority', v_prio, 'confidence', p_confidence));
  IF coalesce(p_confidence < 0.5, FALSE) THEN
    PERFORM log_event(v_ticket, NULL, 'flagged_review', jsonb_build_object('confidence', p_confidence));
  END IF;
  PERFORM route_ticket(v_ticket);
  out_ticket_id := v_ticket; out_outcome := 'created'; RETURN NEXT;
END $$;

CREATE FUNCTION set_ticket_status(p_ticket bigint, p_new ticket_status, p_actor bigint)
RETURNS void LANGUAGE plpgsql SET lock_timeout = '5s' AS $$
DECLARE t tickets%ROWTYPE; a users%ROWTYPE;
BEGIN
  SELECT * INTO a FROM users WHERE id = p_actor AND is_active;
  IF NOT FOUND THEN RAISE EXCEPTION 'actor % invalid', p_actor USING ERRCODE = 'TK006'; END IF;
  SELECT * INTO t FROM tickets WHERE id = p_ticket FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'ticket % not found', p_ticket USING ERRCODE = 'TK006'; END IF;
  IF a.role = 'employee' AND t.assigned_to IS DISTINCT FROM a.id THEN
    RAISE EXCEPTION 'ticket % is not assigned to you', p_ticket USING ERRCODE = 'TK004';
  END IF;
  IF NOT ((t.status = 'assigned'    AND p_new IN ('in_progress', 'solved'))
       OR (t.status = 'in_progress' AND p_new = 'solved')) THEN
    RAISE EXCEPTION 'invalid transition % -> %', t.status, p_new USING ERRCODE = 'TK005';
  END IF;
  UPDATE tickets
     SET status = p_new,
         opened_at = COALESCE(opened_at, now()),
         solved_at = CASE WHEN p_new = 'solved' THEN now() END
   WHERE id = p_ticket;
  PERFORM log_event(p_ticket, p_actor, 'status_changed', jsonb_build_object('from', t.status, 'to', p_new));
END $$;

CREATE FUNCTION transfer_department(p_ticket bigint, p_new_dept int, p_actor bigint)
RETURNS bigint LANGUAGE plpgsql SET lock_timeout = '5s' AS $$
DECLARE t tickets%ROWTYPE; a users%ROWTYPE; v_user bigint;
BEGIN
  SELECT * INTO a FROM users WHERE id = p_actor AND is_active;
  IF NOT FOUND THEN RAISE EXCEPTION 'actor % invalid', p_actor USING ERRCODE = 'TK006'; END IF;
  PERFORM 1 FROM departments WHERE id = p_new_dept AND is_active;
  IF NOT FOUND THEN RAISE EXCEPTION 'department % invalid', p_new_dept USING ERRCODE = 'TK006'; END IF;

  PERFORM pg_advisory_xact_lock(1, p_new_dept);
  SELECT * INTO t FROM tickets WHERE id = p_ticket FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'ticket % not found', p_ticket USING ERRCODE = 'TK006'; END IF;
  IF a.role = 'employee' AND t.assigned_to IS DISTINCT FROM a.id THEN
    RAISE EXCEPTION 'ticket % is not assigned to you', p_ticket USING ERRCODE = 'TK004';
  END IF;
  IF t.status NOT IN ('unassigned', 'assigned', 'in_progress') OR t.department_id = p_new_dept THEN
    RAISE EXCEPTION 'ticket % cannot be transferred', p_ticket USING ERRCODE = 'TK002';
  END IF;

  INSERT INTO department_corrections (ticket_id, predicted_department_id, corrected_department_id, corrected_by)
  VALUES (p_ticket, t.predicted_department_id, p_new_dept, p_actor);
  IF t.assigned_to IS NOT NULL THEN
    INSERT INTO ticket_assignments (ticket_id, from_user_id, to_user_id, assigned_by, reason)
    VALUES (p_ticket, t.assigned_to, NULL, p_actor, 'dept_transfer');
  END IF;
  UPDATE tickets
     SET department_id = p_new_dept, status = 'unassigned',
         assigned_to = NULL, assigned_at = NULL, opened_at = NULL
   WHERE id = p_ticket;
  PERFORM log_event(p_ticket, p_actor, 'transferred',
                    jsonb_build_object('from', t.department_id, 'to', p_new_dept));
  v_user := pick_employee(p_new_dept);
  IF v_user IS NOT NULL THEN PERFORM assign_ticket(p_ticket, v_user, p_actor, 'dept_transfer'); END IF;
  RETURN v_user;
END $$;

CREATE FUNCTION deactivate_user(p_user bigint, p_by bigint) RETURNS int
LANGUAGE plpgsql SET lock_timeout = '5s' AS $$
DECLARE v_dept int; r record; v_to bigint; n int := 0;
BEGIN
  SELECT department_id INTO v_dept FROM users WHERE id = p_user AND role = 'employee';
  IF NOT FOUND THEN RAISE EXCEPTION 'employee % not found', p_user USING ERRCODE = 'TK006'; END IF;
  PERFORM pg_advisory_xact_lock(1, v_dept);
  UPDATE users SET is_active = FALSE, availability = 'offline' WHERE id = p_user;
  FOR r IN SELECT id FROM tickets WHERE assigned_to = p_user AND status IN ('assigned', 'in_progress')
            ORDER BY id FOR UPDATE LOOP
    v_to := pick_employee(v_dept);
    IF v_to IS NULL THEN
      UPDATE tickets SET status = 'unassigned', assigned_to = NULL, assigned_at = NULL, opened_at = NULL
       WHERE id = r.id;
      INSERT INTO ticket_assignments (ticket_id, from_user_id, to_user_id, assigned_by, reason)
      VALUES (r.id, p_user, NULL, p_by, 'user_deactivated');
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
    JOIN tickets t2 ON t2.id <> t1.id
   WHERE t1.id = p_ticket AND t1.embedding IS NOT NULL
     AND t2.created_at >= now() - p_window
     AND t2.status <> 'solved'
     AND t2.embedding IS NOT NULL
     AND (t2.embedding <=> t1.embedding) <= (1 - p_threshold);
$$;

CREATE FUNCTION detect_outage(p_ticket bigint, p_window interval DEFAULT '10 minutes',
                              p_threshold real DEFAULT 0.80, p_min_count int DEFAULT 10)
RETURNS bigint LANGUAGE plpgsql SET lock_timeout = '5s' AS $$
DECLARE v_dept int; v_subject text; v_ids bigint[]; v_inc bigint;
BEGIN
  SELECT department_id, subject INTO v_dept, v_subject FROM tickets WHERE id = p_ticket;
  IF NOT FOUND THEN RAISE EXCEPTION 'ticket % not found', p_ticket USING ERRCODE = 'TK006'; END IF;
  PERFORM pg_advisory_xact_lock(1, v_dept);

  SELECT array_agg(similar_id) INTO v_ids FROM find_similar_recent(p_ticket, p_window, p_threshold);
  v_ids := coalesce(v_ids, '{}') || p_ticket;
  IF cardinality(v_ids) < p_min_count THEN RETURN NULL; END IF;

  SELECT i.id INTO v_inc
    FROM tickets t JOIN incidents i ON i.id = t.incident_id
   WHERE t.id = ANY (v_ids) AND i.status <> 'resolved'
   ORDER BY i.id LIMIT 1;
  IF v_inc IS NULL THEN
    INSERT INTO incidents (title, department_id)
    VALUES (left('Outage: ' || coalesce(nullif(v_subject, ''), 'similar complaints'), 200), v_dept)
    RETURNING id INTO v_inc;
  ELSE
    PERFORM 1 FROM incidents WHERE id = v_inc FOR UPDATE;
  END IF;

  PERFORM 1 FROM tickets WHERE id = ANY (v_ids) ORDER BY id FOR UPDATE;

  INSERT INTO ticket_assignments (ticket_id, from_user_id, to_user_id, assigned_by, reason)
  SELECT id, assigned_to, NULL, NULL, 'incident_grouped'
    FROM tickets WHERE id = ANY (v_ids) AND status = 'assigned';
  INSERT INTO ticket_events (ticket_id, event_type, payload)
  SELECT id, 'grouped', jsonb_build_object('incident_id', v_inc)
    FROM tickets WHERE id = ANY (v_ids) AND status IN ('unassigned', 'assigned');
  UPDATE tickets
     SET status = 'grouped', assigned_to = NULL, assigned_at = NULL, opened_at = NULL, incident_id = v_inc
   WHERE id = ANY (v_ids) AND status IN ('unassigned', 'assigned');
  UPDATE tickets SET incident_id = v_inc
   WHERE id = ANY (v_ids) AND status = 'in_progress' AND incident_id IS NULL;
  RETURN v_inc;
END $$;

CREATE FUNCTION resolve_incident(p_incident bigint, p_by bigint) RETURNS int
LANGUAGE plpgsql SET lock_timeout = '5s' AS $$
DECLARE n int;
BEGIN
  PERFORM 1 FROM incidents WHERE id = p_incident AND status <> 'resolved' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'incident % not found or already resolved', p_incident USING ERRCODE = 'TK006'; END IF;
  PERFORM 1 FROM tickets WHERE incident_id = p_incident AND status = 'grouped' ORDER BY id FOR UPDATE;
  INSERT INTO ticket_events (ticket_id, actor_id, event_type, payload)
  SELECT id, p_by, 'incident_resolved', jsonb_build_object('incident_id', p_incident)
    FROM tickets WHERE incident_id = p_incident AND status = 'grouped';
  UPDATE tickets SET status = 'solved', solved_at = now()
   WHERE incident_id = p_incident AND status = 'grouped';
  GET DIAGNOSTICS n = ROW_COUNT;
  UPDATE incidents SET status = 'resolved', resolved_at = now(), resolved_by = p_by WHERE id = p_incident;
  RETURN n;
END $$;

-- ---------------------------------------------------------------------
-- 9. VIEWS
-- ---------------------------------------------------------------------
CREATE VIEW v_employee_load AS
SELECT u.id, u.name, u.post, u.department_id, u.availability,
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

CREATE VIEW v_unattended_tickets AS
SELECT t.id, t.created_at, t.sender_email, t.subject, t.department_id, t.priority, t.status,
       t.assigned_to, u.name AS assignee_name, t.version,
       CASE WHEN t.status = 'unassigned' THEN 'no_employee' ELSE 'employee_offline' END AS reason
  FROM tickets t LEFT JOIN users u ON u.id = t.assigned_to
 WHERE t.status = 'unassigned'
    OR (t.status = 'assigned' AND t.opened_at IS NULL AND u.availability = 'offline');

CREATE VIEW v_master_feed AS
SELECT t.id, t.created_at, t.sender_email, t.subject, d.name AS department, t.priority, t.status,
       t.needs_review, t.incident_id, t.assigned_to, u.name AS assignee_name,
       u.availability AS assignee_state, t.version
  FROM tickets t
  JOIN departments d ON d.id = t.department_id
  LEFT JOIN users u ON u.id = t.assigned_to;

CREATE VIEW v_manager_summary AS
SELECT count(*)                                              AS total,
       count(*) FILTER (WHERE status = 'solved')             AS done,
       count(*) FILTER (WHERE status IN ('assigned', 'in_progress')) AS pending,
       count(*) FILTER (WHERE status = 'unassigned')         AS unassigned,
       count(*) FILTER (WHERE status = 'grouped')            AS grouped,
       count(*) FILTER (WHERE needs_review AND status <> 'solved') AS needs_review,
       (SELECT count(*) FROM incidents WHERE status <> 'resolved') AS open_incidents
  FROM tickets;

CREATE VIEW v_incident_summary AS
SELECT i.id, i.title, i.status, i.department_id, i.assigned_to, i.created_at, i.resolved_at,
       count(t.id) AS ticket_count
  FROM incidents i LEFT JOIN tickets t ON t.incident_id = i.id
 GROUP BY i.id;

CREATE VIEW v_dept_all_offline AS
SELECT d.id AS department_id, d.name,
       (SELECT count(*) FROM tickets t WHERE t.department_id = d.id AND t.status = 'assigned' AND t.opened_at IS NULL) AS waiting_tickets
  FROM departments d
 WHERE EXISTS (SELECT 1 FROM users u WHERE u.department_id = d.id AND u.role = 'employee' AND u.is_active)
   AND NOT EXISTS (SELECT 1 FROM users u WHERE u.department_id = d.id AND u.role = 'employee'
                   AND u.is_active AND u.availability <> 'offline');

-- ---------------------------------------------------------------------
-- 10. SEED DATA
-- ---------------------------------------------------------------------
INSERT INTO departments (name, default_priority) VALUES
  ('UI', 'P3'), ('Backend', 'P2'), ('Payment', 'P1'), ('Delivery', 'P2'), ('Account', 'P2');

INSERT INTO priority_rules (keyword, department_id, priority) VALUES
  ('fraud', NULL, 'P0'), ('hacked', NULL, 'P0'), ('unauthorized', NULL, 'P0'),
  ('money deducted', NULL, 'P0'), ('account locked', NULL, 'P1'),
  ('payment failed', NULL, 'P1'), ('refund', NULL, 'P1'), ('not delivered', NULL, 'P2');

-- ---------------------------------------------------------------------
-- 11. APP ROLE
-- ---------------------------------------------------------------------
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'app_user') THEN CREATE ROLE app_user NOLOGIN; END IF;
END $$;
GRANT USAGE ON SCHEMA public TO app_user;
GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA public TO app_user;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO app_user;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO app_user;
