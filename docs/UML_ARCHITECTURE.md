# Qres — Complete End-to-End UML & System Architecture Documentation

> **Project Name:** Qres (Quick Response & Smart Email Triage)  
> **Description:** Multi-tenant B2B SaaS platform that automatically ingests customer complaint emails via IMAP, cleans noisy HTML/PII, classifies each complaint into the right department with ML (`TF-IDF + LogisticRegression`, later hybrid `MiniLM ONNX INT8`), assigns hybrid urgency priority (`P0–P3`), groups mass outages via `pgvector`, routes work fairly to the least-loaded active employee under PostgreSQL advisory locks, and exposes live Manager & Employee dashboards with strict 5-layer Row-Level Security (RLS).  
> **Tech Stack:** Python `3.15.2` (`.venv`, Apple Silicon `arm64`), FastAPI, SQLAlchemy 2, PostgreSQL 16 + `pgvector` + `citext`, Pydantic v2, PyJWT (`HS256`), `passlib` + `bcrypt`, `scikit-learn 1.10` + `joblib`, `BeautifulSoup` + regex (Phase 3), `imap-tools` + `APScheduler` (Phase 4), `MiniLM-L6-v2 ONNX INT8` (Phase 10), React + Vite + Tailwind + Recharts (Phase 9), Docker & Docker Compose, GitHub Actions CI.  
> **Users / Actors:** `Customer`, `OrgAdmin` (`vikram@orbitdesk.com`), `SupportEmployee` (`meera@orbitdesk.com`), `EmailWorker`, `GmailIMAP`, `MLService`, `EmailProvider`.  
> **Key Features:** Multi-tenant workspace onboarding & email verification, hardened brute-force-protected JWT login with `token_version` revocation, 5-layer `FORCE RLS` isolation, automated email ingestion & deduplication, 24h repeat-sender threading, ML department classification with confidence & low-signal review flags + active-dept filtering, hybrid `P0–P3` priority rules, weighted least-load routing with advisory locks, outage incident grouping (`cos > 0.80`, `>=10` in 10m), manager reassign & employee transfer feedback loop, gated ML retraining.  
> **Implementation Status Legend:** Sections clearly mark **`[Implemented]`** (Phases 0–2, live in repo) vs **`[Planned]`** (Phases 3–13, aligned with `schema_mt.sql` and `README.md`).

---

## PART 1: REQUIREMENTS

### 1. Problem Statement, Goals, and Scope

#### Problem Statement
Growing SaaS and e-commerce teams receive hundreds of mixed customer complaints in a single shared support inbox. Manual triage causes slow routing, unfair workloads, tickets stalled on offline employees, missed urgent fraud/security complaints, and overwhelmed teams during mass outages. Multi-tenant startups also cannot risk leaking one company's tickets or credentials into another company's workspace.

#### Goals
1. **Automate triage end-to-end:** Clean, classify (`UI`, `Backend`, `Payment`, `Delivery`, `Account`), prioritize (`P0–P3`), and route incoming complaint emails in under 60 seconds from arrival.
2. **Guarantee tenant isolation:** Enforce defense-in-depth multi-tenant isolation across 5 database layers so zero cross-organization leakage can happen even if an application bug occurs.
3. **Fair & race-safe routing:** Distribute weighted open workload evenly across active employees using PostgreSQL transaction-scoped advisory locks and atomic transactions.
4. **Stay lean & free-tier friendly:** Run MVP inference in `<1 ms` CPU and `<100 KB` model size (`83.1 KB`, `0.205 ms`), fitting comfortably on a `512 MB` RAM web tier.
5. **Improve safely over time:** Capture human department corrections in `department_corrections` and swap models only when held-out `test.csv` Macro-F1 improves.

#### Scope

| In Scope (MVP Phases 0–9 + 13) | In Scope (Add-ons Phases 10–12) | Out of Scope |
| :--- | :--- | :--- |
| Multi-tenant workspace signup, email verification, resend (60s cooldown, anti-enumeration) | 24h repeat-sender threading (`ingest_email` already supports it in DB) | Outbound customer SMTP auto-replies & live chat widgets |
| Shared hardened login, account lockout (5 fails / 15m), LRU cache, `token_version` revocation | Mass outage detection via `MiniLM ONNX INT8` + `pgvector` (`cos > 0.80`, `>=10` in 10m) | Voice/IVR call transcription or WhatsApp/Slack ticket channels |
| Admin employee onboarding with forced temp-password change | Zero-retrain dynamic custom company departments via `departments` embedding (`vector(384)`) | Billing, subscriptions, or Stripe invoicing |
| `TF-IDF + LogReg` baseline classifier (`0.8965` Macro-F1) + `ml/predict.py` safety guards | `DistilBERT` Colab GPU comparison vs `TF-IDF` baseline | Full RBAC beyond `admin` and `employee` roles |
| HTML/signature/PII cleaner, IMAP 30s poller, hybrid `P0–P3` rules, weighted least-load routing | Feedback-driven gated weekly retraining (`model_versions`) | Native iOS/Android mobile apps |
| Role-protected FastAPI APIs, React + Vite Manager & Employee dashboards (5s polling) | Auto-generate custom department keywords via one-time LLM call (optional admin UX) | Custom workflow scripting engine per tenant |
| Docker Compose, pytest, Locust load test (100 tickets/min), GitHub Actions CI | Multi-region HA database clustering | Enterprise SSO / SAML / SCIM |

---

### 2. Stakeholders and Actors

| Actor / Stakeholder | Canonical Name | Role & Responsibilities | Primary Interactions |
| :--- | :--- | :--- | :--- |
| End Customer | `Customer` | External user submitting complaint emails and follow-ups | Sends complaint emails to a tenant's support mailbox (`GmailIMAP`) |
| Organization Admin / Manager | `OrgAdmin` | Signs up company workspace (e.g., `vikram@orbitdesk.com`), adds employees, manages mailboxes/departments/rules, monitors dashboards, reassigns stalled tickets, resolves outage incidents | Web UI -> FastAPI (`/auth/*`, `/manager/*`, `/tickets/*`, `/incidents/*`) |
| Support Employee | `SupportEmployee` | Handles assigned tickets (e.g., `meera@orbitdesk.com`), changes temp password on first login, toggles availability (`online`/`busy`/`offline`), updates ticket status, transfers misclassified tickets | Web UI -> FastAPI (`/auth/*`, `/me/*`, `/tickets/*`) |
| Background Email Worker | `EmailWorker` | Polls active tenant mailboxes on a 30s schedule under `worker_user` lease locking, cleans text, calls `MLService`, persists atomically via `ingest_email()`, marks IMAP `SEEN` only after commit | `APScheduler` -> `GmailIMAP`, `MLService`, PostgreSQL (`worker_user`) |
| External Mail Server | `GmailIMAP` | Hosts tenant inbox via IMAP over TLS (port 993) with app password | Receives `Customer` mail; serves `UNSEEN` messages and `SEEN` flags to `EmailWorker` |
| ML Classification Service | `MLService` | Runs `ml/predict.py` (`model.pkl` cached in RAM; Phase 10 adds `MiniLM ONNX INT8` embeddings) and periodic gated retraining | Invoked by `EmailWorker` (`predict_with_review()`); writes `model_versions` / `ml/artifacts/` |
| Transactional Email Provider | `EmailProvider` | Delivers account verification links (and future password reset / alert emails) in production (`APP_ENV=production`) | Called by Backend API after signup / resend-verification |
| Project Owner / DevOps | *Stakeholder* | Operates Docker/Render deployments, migrations, backups, CI/CD, and secret rotation | GitHub Actions, Render, Postgres superuser migrations |

---

### 3. Functional Requirements

| ID | Requirement | Status | Priority |
| :--- | :--- | :--- | :--- |
| **FR-1** | Create a new tenant workspace (`organizations`), seed 5 default departments (`UI`, `Backend`, `Payment`, `Delivery`, `Account`) + 8 priority rules, create first `admin` user, and store SHA-256 hash of a 24h single-use verification token. | Implemented | Must |
| **FR-2** | Verify user email via single-use SHA-256 token (`verify_email`) and support resending tokens with a 60s cooldown, revoking old unused tokens, and returning identical anti-enumeration responses. | Implemented | Must |
| **FR-3** | Authenticate admins and employees across all organizations from a shared `/auth/login`, enforce bcrypt verification (<=72 UTF-8 bytes), constant-time dummy check for unknown emails, 5-failure/15m lockout, LRU lock cache (`429`), per-email semaphore (`5`), and issue JWT containing `sub`, `org_id`, `role`, and `tv`. | Implemented | Must |
| **FR-4** | Enforce `must_change_password` lock on employee first login (`403` on normal APIs) and allow `/auth/change-password` to update hash, clear flag, and increment `token_version` (`tv+1`) to revoke all prior JWTs immediately. | Implemented | Must |
| **FR-5** | Allow `OrgAdmin` to add employees inside their own org (`POST /manager/employees`) with temp password, verify active department, release DB pool before bcrypt, re-bind RLS, and auto-route waiting `unassigned` tickets (`route_unassigned`). | Implemented | Must |
| **FR-6** | Enforce 5-layer multi-tenant isolation (`SET LOCAL app.current_org_id`, `FORCE RLS`, composite FK `(org_id, id)`, context-derived functions, 3 least-privilege DB roles with column REVOKE). | Implemented | Must |
| **FR-7** | Prepare balanced, leak-free ML datasets (`ml/prepare_data.py`), train & evaluate `TF-IDF + LogisticRegression` (`ml/train.py`), export `model.pkl` + `metrics.json` + `confusion_matrix.png`, and classify text via cached `ml/predict.py` with `allowed_departments` filtering, `inactive_top_conflict`, and `known_tokens < 2` review flags. | Implemented | Must |
| **FR-8** | Clean raw incoming emails (`worker/cleaner.py`): strip HTML tags, quoted reply chains, and signatures; mask `<EMAIL>`, `<PHONE>`, `<URL>`; preserve numbers like `500`, `502`, `503`, `504`, `2FA`; join Subject + Body. | Planned (Phase 3) | Must |
| **FR-9** | Manage encrypted tenant IMAP mailboxes (`add_mailbox`, AES/KMS ciphertext + `key_version`) and poll active due mailboxes every 30s using `claim_mailbox()` (`FOR UPDATE SKIP LOCKED` lease) and `release_mailbox()` with exponential backoff up to 1 hour. | DB Ready / Worker Planned (Phase 4) | Must |
| **FR-10** | Deduplicate incoming emails per `(org_id, message_id)` under `lock_message()`, thread replies via `in_reply_to` or 24h open same-sender window (`outcome='appended'`), and mark IMAP `SEEN` only after DB commit succeeds. | DB Ready / Worker Planned (Phases 4, 7, 10) | Must |
| **FR-11** | Compute hybrid ticket priority (`P0–P3`) using word-boundary regex keyword rules (`priority_rules`, org-wide or dept-specific) with fallback to `departments.default_priority`. | DB Ready / API+Tests Planned (Phase 5) | Must |
| **FR-12** | Route tickets to the active employee in the target department with minimum weighted open load (`P0=5, P1=3, P2=2, P3=1`), tie-broken by oldest `last_assigned_at` then `user.id`, under `lock_dept()`. Leave `status='unassigned'` if no active employee exists. | DB Ready / Integration Planned (Phases 6–7) | Must |
| **FR-13** | Support optimistic-locked manager reassignment (`assign_ticket` with `p_expected_version` returning `TK001 -> 409` on stale write) and automatic reassignment when deactivating an employee (`deactivate_user`). | DB Ready / API Planned (Phase 8) | Must |
| **FR-14** | Support employee ticket lifecycle updates (`assigned -> in_progress | solved`, `in_progress -> solved`), availability toggle (`online`, `busy`, `offline`), and wrong-department transfer (`transfer_department`), logging corrections to `department_corrections`. | DB Ready / API Planned (Phase 8) | Must |
| **FR-15** | Serve live Manager Dashboard views (`v_manager_summary`, `v_employee_load` with orange/grey/normal card states, `v_unattended_tickets`, `v_master_feed`, `v_incident_summary`, `v_dept_all_offline`) via REST APIs and React UI with 5s polling. | DB Views Ready / API+UI Planned (Phases 8–9) | Must |
| **FR-16** | Allow `OrgAdmin` to add/deactivate (`is_active=FALSE`) tenant departments and manage `priority_rules`, with optional one-time AI keyword generation assistant. | Planned (Phase 8+) | Should |
| **FR-17** | Generate 384-dim embeddings (`MiniLM-L6-v2 ONNX INT8`), detect mass outages (`>=10` similar open tickets in 10m with `cosine > 0.80`), group tickets into one `incidents` row, and bulk-close grouped tickets via `resolve_incident()`. | DB Ready / Worker+UI Planned (Phase 10) | Should |
| **FR-18** | Match custom unseen company departments (e.g., `Tailoring`, `Legal`) dynamically using per-org `departments.description` + `embedding vector(384)` when `model.pkl` confidence is low or dept is outside the 5 core labels. | Planned (Phase 10) | Could |
| **FR-19** | Capture failed ingestions in dead-letter table `ingestion_failures` (incrementing `attempts` per `(org_id, message_id)`) without crashing the polling worker. | DB Ready / Worker Planned (Phases 4, 7) | Must |
| **FR-20** | Run gated retraining (`ml/retrain.py`) from opted-in orgs (`organizations.allow_ml_training = TRUE`) + `department_corrections`, promoting a new `model_versions` row only if held-out `test.csv` Macro-F1 improves over `0.8965`. | Planned (Phase 12) | Should |

---

### 4. Non-Functional Requirements

| Category | Requirement & Measurable Target |
| :--- | :--- |
| **Performance** | Baseline ML inference `<10 ms` (achieved **`0.205 ms/email`**); `/health` async non-blocking; DB `statement_timeout=10s`, `idle_in_transaction_session_timeout=15s`, `lock_timeout=5s`; target sustained ingestion `>=100 tickets/min` (Phase 13 Locust). |
| **Security** | Fail-closed `APP_ENV=production` (hides `/docs`, `/redoc`, `/openapi.json` and suppresses `dev_verify_token`); `JWT_SECRET >= 32 bytes`; bcrypt passwords (`<=72 UTF-8 bytes`); SHA-256 hashed verification tokens; encrypted IMAP credentials (`password_ciphertext`); column-level `REVOKE` on `password_hash` and ciphertext; parameterized SQL only; constant-time dummy bcrypt; safe SQLSTATE-to-HTTP mapping (no schema leaks); immutable append-only audit tables (`TK009`); immutable tenant IDs (`TK012`). |
| **Scalability** | Bounded SQLAlchemy pool per Uvicorn worker (`DB_POOL_SIZE=10`, `DB_MAX_OVERFLOW=10`, `DB_POOL_TIMEOUT=15s` -> `4 workers x 20 = 80 < 100` Postgres max); DB connection released before ~150ms bcrypt; `ticket_events` RANGE-partitioned monthly; org-scoped advisory locks prevent cross-org blocking; `SKIP LOCKED` allows horizontal worker scaling. |
| **Reliability** | Atomic DB transactions (`ingest_email`); IMAP `SEEN` marked strictly after DB commit; retry with exponential backoff + jitter (`run_with_db_retry`) on `40P01` deadlock / `55P03` lock timeout; worker mailbox backoff up to 1h; DLQ (`ingestion_failures`) isolates poison emails; last-admin guard trigger (`TK011`). |
| **Usability** | Swagger `/docs` in dev; clear safe HTTP error messages; Manager card states (`normal`, `grey`, `orange`) and `v_dept_all_offline` alert banner; `review_threshold=0.40` limits manual review flags (`14.2%` on val, `95.8%` accuracy on auto-routed emails). |
| **Privacy & Compliance** | PII masked (`<EMAIL>`, `<PHONE>`, `<URL>`) in `body_clean` before ML inference; `organizations.allow_ml_training` defaults to `FALSE` (explicit opt-in required before using tenant tickets for shared retraining); zero third-party LLM calls on live customer emails in MVP. |
| **Cost / Footprint** | MVP ML model size `83.1 KB` (fits `512 MB` RAM free tier comfortably); Phase 10 `MiniLM ONNX INT8` targets `~23 MB` model with zero PyTorch dependency. |

---

### 5. Constraints, Dependencies, and Assumptions

#### Constraints
- Local developer machine is Apple Silicon (`arm64`) with no NVIDIA GPU; heavy transformer fine-tuning (Phase 11 `DistilBERT`) must run on Google Colab free T4 GPU.
- Free-tier deployment (Render Web Service Free) caps RAM at `512 MB`, ~`0.1` vCPU, and spins down after 15 min inactivity (~1 min cold start).
- `bcrypt` silently truncates >72 bytes -> enforced strictly as `<=72` UTF-8 bytes in Pydantic and `auth.py`.
- `model.pkl` uses Python pickle/joblib format -> must only load self-trained trusted artifacts.
- `app_user` has no `DELETE` privilege on `departments`, `users`, `tickets`, or `organizations` (soft deactivation via `is_active = FALSE`).

#### External Dependencies
- **PostgreSQL 16** with `pgvector` and `citext` extensions (`pgvector/pgvector:pg16` Docker container).
- **Python packages (installed):** `fastapi`, `uvicorn`, `SQLAlchemy`, `psycopg2-binary`, `pydantic`, `email-validator`, `passlib`, `bcrypt`, `PyJWT`, `python-dotenv`, `alembic`, `pytest`, `numpy`, `pandas`, `scikit-learn`, `joblib`, `matplotlib`, `ipykernel`.
- **Planned packages:** `beautifulsoup4`, `imap-tools`, `APScheduler`, `cryptography` (for `password_ciphertext`), `onnxruntime` + `tokenizers` (Phase 10), `locust` (Phase 13), React + Vite + Tailwind + Recharts (Phase 9).
- **Public dataset (Phase 2, gitignored):** Bitext Customer Support (`ml/data/raw.csv`, 26,872 rows) + audited synthetic SaaS rows (`ml/data/synthetic.csv`, 1,200 rows).

#### Assumptions
1. **A-1:** `EmailProvider` (e.g., Resend / SMTP / SES) will replace `dev_verify_token` output when `APP_ENV=production`.
2. **A-2:** IMAP app password encryption (`key_version`) uses an envelope/Fernet key stored outside Postgres in environment/KMS (`MAILBOX_ENC_KEY`).
3. **A-3:** `needs_review` cutoff discrepancy between `schema_mt.sql` (`p_confidence < 0.5` inside `ingest_email`, line 724) and tuned Phase 2 `ml/reports/metrics.json` (`0.40`) will be aligned via an explicit `p_needs_review` parameter or updated SQL threshold during Phase 7 integration.
4. **A-4:** Multi-tenant custom departments (`departments.description`, `departments.embedding vector(384)`) will be added via an `ALTER TABLE` migration in Phase 10; MVP Phase 2 operates on the 5 seeded core departments with `allowed_departments` filtering.
5. **A-5:** In single-process dev deployment, `ml/predict.py` runs inside the worker/API process; in scaled production, `EmailWorker` runs as a separate container/service from the FastAPI web service.
6. **A-6:** `ticket_events` monthly partition creation (`create_events_partition`) is triggered by a scheduled maintenance job on the 1st of each month (plus pre-creating next month's partition).
7. **A-7:** Frontend JWT storage assumes `Authorization: Bearer <token>` over HTTPS (HttpOnly cookie migration optional for stricter browser hardening).
8. **A-8:** Bitext + synthetic data (`2,250` rows) serves as the MVP training baseline; real tenant-approved feedback will progressively replace synthetic patterns in Phase 12.

---

### 6. Risks and Mitigations

| Risk | Likelihood | Impact | Mitigation |
| :--- | :--- | :--- | :--- |
| Cross-tenant data leak due to missing `WHERE org_id = ...` | Medium | Critical | 5-layer isolation (`SET LOCAL`, `FORCE RLS` fail-closed, composite FK `(org_id, id)`, context-derived DB functions, 3 least-privilege DB roles). |
| Deadlocks / race conditions during concurrent email routing | High | High | Org-scoped advisory locks + strict lock hierarchy (`msg -> dept -> org -> incident -> ticket ORDER BY id`) + `run_with_db_retry` on `40P01`/`55P03`. |
| Duplicate tickets or lost emails if worker crashes mid-run | Medium | High | `lock_message()` + `UNIQUE (org_id, message_id)` + atomic `ingest_email()` transaction + IMAP `SEEN` marked strictly **after** commit. |
| Brute-force login / bcrypt CPU exhaustion exhausting DB pool | High | High | LRU `_EmailLockCache` (`429`, 0 DB, 0 bcrypt), 256-bucket `BoundedSemaphore(5)`, DB connection released **before** bcrypt, async `/health`. |
| Over-flagging `needs_review` causing manager alert fatigue | Medium | Medium | Data-driven `review_threshold=0.40` (cuts val flags from `26.1%` at `0.50` down to `14.2%`, keeping `95.8%` auto accuracy) + Phase 12 feedback loop. |
| Model degradation after retraining or new synthetic bias | Medium | Medium | Locked `test.csv` gate (swap `model.pkl` only if new `test_macro_f1 > old`), `SAFE_STOP_WORDS`, `train-val` gap check, `model_versions` single-active unique index. |
| Render Free `512 MB` OOM crash from PyTorch / heavy LLM | High | High | MVP ships `83.1 KB` `scikit-learn` `model.pkl`; Phase 10 targets quantized `MiniLM ONNX INT8 (~23 MB)` with no PyTorch. |
| Stale manager reassignment overwriting concurrent updates | Medium | Medium | Optimistic locking via `tickets.version` trigger + `p_expected_version` check (`TK001 -> 409 Conflict`). |
| Unhandled poison email crashing IMAP worker loop | Medium | High | Per-message `try/except`, DLQ logging to `ingestion_failures`, per-mailbox `release_mailbox()` exponential backoff up to 1h. |
| `ticket_events` growing unbounded in default partition | Low | Medium | Monthly `RANGE` partitions (`ticket_events_YYYY_MM`) + scheduled `create_events_partition()` maintenance job. |

---

## PART 2: BEHAVIOR DIAGRAMS

### 7. Use Case Diagram

This diagram shows all 7 system actors (`Customer`, `OrgAdmin`, `SupportEmployee`, `EmailWorker`, `GmailIMAP`, `MLService`, `EmailProvider`) and their interactions across onboarding, authentication, ingestion, triage, management, and ML retraining, including `<<include>>` and `<<extend>>` relationships.

```mermaid
flowchart LR
    Customer(["Customer"])
    OrgAdmin(["OrgAdmin"])
    SupportEmployee(["SupportEmployee"])
    EmailWorker(["EmailWorker"])
    GmailIMAP(["GmailIMAP"])
    MLService(["MLService"])
    EmailProvider(["EmailProvider"])

    subgraph QRES["Qres Platform"]
        UC1["UC-01: Signup Workspace"]
        UC2["UC-02: Verify Email"]
        UC3["UC-03: Resend Verification"]
        UC4["UC-04: Login (Shared)"]
        UC5["UC-05: Change Password"]
        UC6["UC-06: Add Employee"]
        UC7["UC-07: Deactivate Employee"]
        UC8["UC-08: Configure Mailbox & Rules"]
        UC9["UC-09: View Manager Dashboard"]
        UC10["UC-10: Reassign Ticket"]
        UC11["UC-11: Resolve Outage Incident"]
        UC12["UC-12: Toggle Availability"]
        UC13["UC-13: View My Ticket Queue"]
        UC14["UC-14: Update Ticket Status"]
        UC15["UC-15: Transfer Wrong Department"]
        UC16["UC-16: Send Complaint Email"]
        UC17["UC-17: Poll Mailbox & Ingest Email"]
        UC18["UC-18: Clean Text & Mask PII"]
        UC19["UC-19: Predict Dept & Review Flag"]
        UC20["UC-20: Assign Priority (P0-P3)"]
        UC21["UC-21: Route Least-Loaded Employee"]
        UC22["UC-22: Detect Outage Spike"]
        UC23["UC-23: Log DLQ Ingestion Failure"]
        UC24["UC-24: Retrain & Promote Model"]
    end

    Customer --> UC16
    UC16 --> GmailIMAP

    OrgAdmin --> UC1
    OrgAdmin --> UC3
    OrgAdmin --> UC4
    OrgAdmin --> UC5
    OrgAdmin --> UC6
    OrgAdmin --> UC7
    OrgAdmin --> UC8
    OrgAdmin --> UC9
    OrgAdmin --> UC10
    OrgAdmin --> UC11
    OrgAdmin --> UC15
    UC1 --> UC2
    UC1 -. "<<include>>" .-> EmailProvider
    UC3 -. "<<include>>" .-> EmailProvider
    UC2 --> OrgAdmin

    SupportEmployee --> UC4
    SupportEmployee --> UC5
    SupportEmployee --> UC12
    SupportEmployee --> UC13
    SupportEmployee --> UC14
    SupportEmployee --> UC15

    EmailWorker --> UC17
    UC17 --> GmailIMAP
    UC17 -. "<<include>>" .-> UC18
    UC17 -. "<<include>>" .-> UC19
    UC17 -. "<<include>>" .-> UC20
    UC17 -. "<<include>>" .-> UC21
    UC17 -. "<<extend>>" .-> UC22
    UC17 -. "<<extend>>" .-> UC23

    UC19 --> MLService
    UC22 --> MLService
    MLService --> UC24
    UC15 -. "<<extend>>" .-> UC24
    UC6 -. "<<extend>>" .-> UC21
    UC7 -. "<<extend>>" .-> UC21
    UC4 -. "<<extend>>" .-> UC5
```

---

### 8. Activity Diagram (Main End-to-End Workflow)

This diagram tracks the full lifecycle from a customer sending a complaint email through IMAP polling, cleaning, ML classification, hybrid priority, deduplication/threading, outage detection, least-load routing, dashboard visibility, and resolution — including loops and failure paths.

```mermaid
flowchart TD
    Start(["Start: Customer Sends Complaint Email"]) --> IMAP["Email lands as UNSEEN in tenant GmailIMAP"]
    IMAP --> Claim["EmailWorker calls claim_mailbox() (SKIP LOCKED lease)"]
    Claim --> HasDue{"Due mailbox found?"}
    HasDue -- "No" --> Sleep["Sleep 30s (APScheduler tick)"]
    Sleep --> Claim
    HasDue -- "Yes" --> Fetch["Fetch UNSEEN mails over IMAP TLS 993"]
    Fetch --> FetchOK{"IMAP fetch succeeded?"}
    FetchOK -- "No" --> RelFail["release_mailbox(p_ok=false) -> exp backoff up to 1h"]
    RelFail --> Sleep

    FetchOK -- "Yes" --> Loop{"More mails in batch?"}
    Loop -- "No" --> RelOK["release_mailbox(p_ok=true, last_uid)"]
    RelOK --> Sleep

    Loop -- "Yes" --> Clean["worker/cleaner.py: Strip HTML, replies, sigs; mask PII"]
    Clean --> Predict["ml/predict.py: predict_with_review(clean, active_depts)"]
    Predict --> Embed["Phase 10: MiniLM ONNX INT8 -> vector(384)"]
    Embed --> BeginTx["Start DB Tx + SET LOCAL app.current_org_id (RLS)"]
    BeginTx --> Ingest["ingest_email(): lock_message + dedup + 24h thread"]

    Ingest --> TxOK{"Commit succeeded?"}
    TxOK -- "No (40P01/55P03)" --> Retry{"Retries left (<=3)?"}
    Retry -- "Yes" --> BeginTx
    Retry -- "No" --> DLQ["Upsert row in ingestion_failures (DLQ)"]
    DLQ --> Loop

    TxOK -- "Yes" --> Seen["Mark email SEEN on GmailIMAP"]
    Seen --> Outcome{"ingest_email outcome?"}
    Outcome -- "duplicate / appended" --> Loop
    Outcome -- "created" --> Outage{"Phase 10: >=10 similar in 10m (cos > 0.80)?"}
    Outage -- "Yes" --> Group["detect_outage(): Create/join Incident, mark grouped"]
    Group --> MgrAlert["Red Incident Banner on OrgAdmin Dashboard"]
    MgrAlert --> ResolveInc["OrgAdmin calls resolve_incident() -> bulk solve"]
    ResolveInc --> Done(["End: Ticket Closed & Audited"])

    Outage -- "No" --> CheckAssigned{"Active employee found?"}
    CheckAssigned -- "No" --> Unassigned["status=unassigned -> Orange Alert on Manager Feed"]
    Unassigned --> Reassign["OrgAdmin adds employee or reassigns ticket"]
    Reassign --> Queue
    CheckAssigned -- "Yes" --> Queue["Appears in SupportEmployee Queue (5s polling)"]

    Queue --> Open["SupportEmployee opens -> in_progress (opened_at set)"]
    Open --> WrongDept{"Wrong department?"}
    WrongDept -- "Yes" --> Transfer["transfer_department(): Log department_corrections + re-route"]
    Transfer --> Queue
    WrongDept -- "No" --> Solve["set_ticket_status('solved') (solved_at set)"]
    Solve --> Done
```

#### 8B. End-to-End Real Email Example Walkthrough (`orbitdesk.com` — Offline Training to Live Ticket & Retrain)

Shows exact concrete input and output values at every stage using `rahul@gmail.com`, `vikram@orbitdesk.com` (`OrgAdmin`), and `meera@orbitdesk.com` (`SupportEmployee`) inside tenant `orbitdesk.com` (`org_id=1`).

```mermaid
flowchart TD
    subgraph Offline["A. Offline Model Training (Phase 2 — Implemented)"]
        D1["raw.csv (26,872 Bitext rows) + synthetic.csv (1,200 audited rows)"] --> D2["ml/prepare_data.py -> clean.csv (2,250 = 450/dept) -> 70/15/15 split"]
        D2 --> D3["ml/train.py -> SAFE_STOP_WORDS + TF-IDF + LogReg (alpha=1.0)"]
        D3 --> D4[("model.pkl (83.1 KB | test Macro-F1 = 0.8965 | 0.205 ms | threshold = 0.40)")]
    end

    subgraph Live["B. Live Complaint Journey (orbitdesk.com, org_id = 1)"]
        E1["Customer rahul@gmail.com sends messy HTML mail to support@orbitdesk.com: 'Urgent double charge | money deducted twice for #9921! Call +91-9876543210. Regards, Rahul'"]
        E1 --> E2["GmailIMAP stores UNSEEN (msg_id = msg-9921@gmail.com)"]
        E2 --> E3["EmailWorker: claim_mailbox(SKIP LOCKED) -> fetch UNSEEN over TLS 993"]
        E3 --> E4["Phase 3 cleaner.py output: 'urgent double charge money deducted twice for [PHONE]'"]
        E4 --> E5["ml/predict.py (lru_cache): active_depts = [UI, Backend, Payment, Delivery, Account]"]
        D4 --> E5
        E5 --> E6["Prediction Output: dept='Payment' | conf=0.81 | known_tokens >= 2 | needs_review=FALSE"]
        E6 --> E7["Phase 10 Optional: MiniLM ONNX INT8 -> vector(384) -> detect_outage(cos > 0.80, >=10 in 10m)"]
        E7 --> E8{"Outage spike detected?"}
        E8 -- "Yes" --> INC["Create incidents row + status='grouped' -> Red Banner for vikram@orbitdesk.com"]
        E8 -- "No" --> DB1["Atomic ingest_email() TX (SET LOCAL app.current_org_id = 1)"]
        DB1 --> DB2["1) lock_message() dedup PASS  2) get_priority() = P0 ('money deducted' rule)"]
        DB2 --> DB3["3) INSERT ticket #101 (Payment, P0, version=1) + ticket_messages + ticket_events('created')"]
        DB3 --> DB4["4) route_ticket(101) -> lock_dept(1, Payment) -> pick_employee() = meera@orbitdesk.com"]
        DB4 --> DB5["5) assign_ticket(101, meera, 'auto') -> status='assigned' + COMMIT"]
        DB5 --> E9["Post-Commit: Mark msg-9921@gmail.com SEEN on GmailIMAP + release_mailbox(ok=TRUE)"]
    end

    subgraph Dash["C. Live Dashboards (5s Polling) & Feedback Loop"]
        E9 --> MGR["vikram@orbitdesk.com Manager Dashboard: Sees #101 (Payment | P0 | meera) via v_master_feed"]
        E9 --> EMP["meera@orbitdesk.com Employee Queue: Opens #101 -> in_progress (opened_at set)"]
        MGR -. "If meera goes offline -> Orange Card -> reassign (TK001 version check)" .-> EMP
        EMP --> RES{"Correct department?"}
        RES -- "Yes" --> SOL["Mark Solved -> status='solved', solved_at set, Done +1"]
        RES -- "No (wrong dept)" --> TR["transfer_department('Backend') -> INSERT department_corrections"]
        TR -. "Weekly Phase 12 ml/retrain.py (allow_ml_training=TRUE only)" .-> GATE{"New test Macro-F1 > 0.8965?"}
        GATE -- "Yes" --> D4
        GATE -- "No" --> KEEP["Keep existing model.pkl active"]
    end
```

---

### 9. Activity Diagrams for Major Sub-Processes

#### 9A. Sub-Process: Tenant Onboarding & Email Verification (`[Implemented]`)

Covers workspace signup, atomic DB seeding, single-use SHA-256 email verification, and anti-enumeration resend with 60s cooldown.

```mermaid
flowchart TD
    S(["Admin submits signup form"]) --> Val["Pydantic validates org_name, slug, admin_name, NormalizedEmailStr, NewPasswordStr"]
    Val --> ValOK{"Input valid?"}
    ValOK -- "No" --> E422["Return 422 Unprocessable Entity"]
    ValOK -- "Yes" --> Hash["hash_password() bcrypt (no DB held)"]
    Hash --> DBFn["Call signup_workspace(): org + 5 depts + 8 rules + admin + SHA-256 token"]
    DBFn --> DBOk{"DB commit OK?"}
    DBOk -- "23505 unique" --> E409["Return 409 slug or email exists"]
    DBOk -- "Other error" --> E400["Return safe 400 / 503 / 504"]
    DBOk -- "Yes" --> Send["Send verification token via EmailProvider (dev_verify_token if APP_ENV=dev)"]
    Send --> Wait["Admin clicks link or calls POST /auth/verify-email"]
    Wait --> Lost{"Token lost or expired?"}
    Lost -- "Yes" --> Resend["POST /auth/resend-verification"]
    Resend --> Cool["resend_verification_token(): check active, unverified & 60s cooldown"]
    Cool --> AntiEnum["Return identical 200 message (anti-enumeration)"]
    AntiEnum --> Wait
    Lost -- "No" --> Verify["verify_email(sha256(token)): set used_at & email_verified_at"]
    Verify --> VOK{"Valid unused unexpired?"}
    VOK -- "No" --> E400V["Return 400 Invalid or expired token"]
    VOK -- "Yes" --> Done(["End: Admin Verified & Ready to Login"])
```

#### 9B. Sub-Process: Hardened Login & Brute-Force Shield (`[Implemented]`)

Details the LRU lock cache, 256-bucket semaphore, pool-release-before-bcrypt pattern, timing-attack guard, and JWT issuance.

```mermaid
flowchart TD
    S(["POST /auth/login"]) --> Norm["Normalize email (strip + lower)"]
    Norm --> Cache1{"Active lock in _EmailLockCache?"}
    Cache1 -- "Yes" --> E429A["Return 429 immediately (0 DB, 0 bcrypt)"]
    Cache1 -- "No" --> Sem["Acquire bucket semaphore (256 buckets, max 5/email, timeout 5s)"]
    Sem --> SemOK{"Slot acquired?"}
    SemOK -- "No" --> E429B["Return 429 Too many concurrent attempts"]
    SemOK -- "Yes" --> Cache2{"Re-check _EmailLockCache?"}
    Cache2 -- "Yes" --> Rel429["Release slot -> Return 429"]
    Cache2 -- "No" --> Lookup["auth_lookup_user(email) -> copy row -> db.rollback()"]
    Lookup --> Exists{"User & Org active?"}
    Exists -- "No" --> Dummy["verify_dummy_password() (~150ms) -> Release -> 401"]
    Exists -- "Yes" --> DBLock{"locked_until > now()?"}
    DBLock -- "Yes" --> CacheSet["Cache lock -> Release -> 429"]
    DBLock -- "No" --> Verify["verify_password() (CPU-only, 0 DB held)"]
    Verify --> Record["record_login(user_id, is_valid) + check lock"]
    Record --> Valid{"Password valid?"}
    Valid -- "No" --> LockedNow{"5th failure triggered lock?"}
    LockedNow -- "Yes" --> CacheLock["Cache lock -> Release -> 429"]
    LockedNow -- "No" --> E401["Release -> 401 Invalid email or password"]
    Valid -- "Yes" --> ClearLock["Clear LRU lock -> Release semaphore"]
    ClearLock --> Verified{"email_verified?"}
    Verified -- "No" --> E403["Return 403 Verify email first"]
    Verified -- "Yes" --> Profile["SET LOCAL org_id -> fetch display name -> db.rollback()"]
    Profile --> JWT["create_access_token(sub, org_id, role, tv, 24h)"]
    JWT --> Done(["End: 200 OK with access_token & must_change_password"])
```

#### 9C. Sub-Process: ML Training, Evaluation & Gated Promotion (`[Phase 2 Implemented, Phase 12 Loop Planned]`)

Shows how raw public and synthetic data flow into a locked evaluation split, tuned pipeline, one-time test exam, and gated artifact swap.

```mermaid
flowchart TD
    S(["Start: raw.csv + synthetic.csv (+ Phase 12 corrections)"]) --> Prep["ml/prepare_data.py: Filter intents, strip {{...}}/#ID, round-robin 450/dept"]
    Prep --> Dedupe["Drop blanks, dupes & cross-dept conflicts -> clean.csv (2,250)"]
    Dedupe --> Split["Stratified 70/15/15 split + assert isdisjoint() (0 leakage)"]
    Split --> Train["ml/train.py: SAFE_STOP_WORDS + TF-IDF + LogReg(alpha=1/C)"]
    Train --> Grid["Grid search (ngram x C) on val.csv; inspect train-val gap"]
    Grid --> Check["Inspect top words, errors, val threshold (0.40) & tricky emails"]
    Check --> Refit["Refit winner (ngram=(1,1), C=1.0) on train+val (1,912 rows)"]
    Refit --> Test["Run ONCE on locked test.csv (338 rows) + 100-call latency check"]
    Test --> Gate{"New test Macro-F1 > Previous active model?"}
    Gate -- "No (Phase 12)" --> Reject["Reject candidate; keep current model.pkl active"]
    Gate -- "Yes" --> Save["Save model.pkl (83.1 KB), metrics.json, confusion_matrix.png"]
    Save --> Reg["Phase 12: Insert model_versions row & flip is_active=TRUE"]
    Reg --> Done(["End: Live ml/predict.py serves updated artifact"])
```

#### 9D. Sub-Process: Department Routing & Employee Deactivation (`[DB Ready]`)

Shows how advisory locking guarantees race-free weighted least-load routing and safe reassignment when an employee is deactivated.

```mermaid
flowchart TD
    S(["Trigger: route_ticket / route_unassigned / deactivate_user"]) --> Lock["Acquire org-scoped lock_dept(org_id, dept_id)"]
    Lock --> Mode{"Deactivating employee?"}
    Mode -- "Yes" --> MarkOff["Set user is_active=FALSE, availability='offline'"]
    MarkOff --> FetchOpen["Select employee's assigned/in_progress tickets ORDER BY id FOR UPDATE"]
    FetchOpen --> LoopT{"More tickets?"}
    Mode -- "No" --> Pick["pick_employee(dept): active, min SUM(ticket_weight), oldest assigned_at, id"]
    LoopT -- "Yes" --> Pick
    LoopT -- "No" --> Done(["End: Commit atomically (advisory lock released)"])
    Pick --> Found{"Active employee found?"}
    Found -- "No" --> SetUn["status='unassigned', log event 'unassigned'"]
    Found -- "Yes" --> Assign["assign_ticket(): UPDATE ticket, INSERT ticket_assignments + ticket_events"]
    SetUn --> Next{"In loop?"}
    Assign --> Next
    Next -- "Yes" --> LoopT
    Next -- "No" --> Done
```

---

### 10. Sequence Diagrams

> **Actor Coverage Check:** `Customer`, `OrgAdmin`, `SupportEmployee`, `EmailWorker`, `GmailIMAP`, `MLService`, and `EmailProvider` all appear below.

#### 10A. Workspace Signup, Verification & Resend (`[Implemented]`)

Shows `OrgAdmin` onboarding through FastAPI, PostgreSQL (`signup_workspace`, `verify_email`, `resend_verification_token`), and `EmailProvider`, including duplicate-slug `409` and expired-token retry.

```mermaid
sequenceDiagram
    actor OrgAdmin
    participant UI as "Web UI / Swagger"
    participant API as "FastAPI (main.py)"
    participant DB as "PostgreSQL (platform_fn)"
    participant EP as "EmailProvider"

    OrgAdmin->>UI: Submit org_name, slug, name, email, password
    UI->>API: POST /auth/signup-workspace
    API->>API: hash_password() (bcrypt, 0 DB held)
    API->>DB: SELECT signup_workspace(..., token_hash)
    alt Duplicate slug or email (SQLSTATE 23505)
        DB-->>API: IntegrityError (23505)
        API-->>UI: 409 Workspace slug or email already exists
        UI-->>OrgAdmin: Show conflict error
    else Created
        DB-->>API: out_org_id, out_user_id (org + 5 depts + 8 rules + admin)
        API->>EP: Dispatch verification link (raw_token)
        EP-->>OrgAdmin: Deliver verification email
        API-->>UI: 201 Created (dev_verify_token in dev only)
    end

    opt Token lost or expired
        OrgAdmin->>UI: Click Resend Verification
        UI->>API: POST /auth/resend-verification (email)
        API->>DB: SELECT resend_verification_token(email, new_hash)
        DB-->>API: user_id (if active, unverified & >60s cooldown) or NULL
        opt Fresh token minted
            API->>EP: Send new verification email
            EP-->>OrgAdmin: Deliver new link
        end
        API-->>UI: 200 Generic anti-enumeration message
    end

    OrgAdmin->>UI: Click verification link
    UI->>API: POST /auth/verify-email (raw_token)
    API->>DB: SELECT verify_email(sha256(raw_token))
    alt Valid unused & unexpired
        DB-->>API: user_id (email_verified_at set)
        API-->>UI: 200 verified=true
    else Expired or reused
        DB-->>API: NULL
        API-->>UI: 400 Invalid or expired verification token
    end
```

#### 10B. Shared Login, Brute-Force Lockout & Password Change (`[Implemented]`)

Covers both `OrgAdmin` and `SupportEmployee` signing in, brute-force `429` lock caching, and forced first-login password change bumping `token_version` (`tv+1`).

```mermaid
sequenceDiagram
    actor SupportEmployee
    participant UI as "React Login UI"
    participant API as "FastAPI (login.py + deps.py)"
    participant Cache as "LRU Lock Cache & Semaphores"
    participant DB as "PostgreSQL (app_user / platform_fn)"

    SupportEmployee->>UI: Enter email + temp password
    UI->>API: POST /auth/login
    API->>Cache: Check active lock & acquire bucket semaphore (max 5)
    alt Locked in cache or semaphore timeout
        Cache-->>API: Blocked
        API-->>UI: 429 Too many / Account temporarily locked
    else Allowed
        API->>DB: SELECT auth_lookup_user(email) + rollback (pool freed)
        DB-->>API: User auth record
        API->>API: verify_password() (CPU-only bcrypt)
        API->>DB: SELECT record_login(user_id, is_valid)
        alt Invalid password (5th failure)
            DB-->>API: locked_until set (+15 min)
            API->>Cache: Cache lock timestamp
            API-->>UI: 429 Account temporarily locked
        else Valid password
            API->>Cache: Clear lock & release semaphore
            API->>DB: SET LOCAL org_id + SELECT name FROM users
            DB-->>API: Display name (RLS enforced)
            API-->>UI: 200 access_token (tv=1), must_change_password=true
        end
    end

    SupportEmployee->>UI: Try accessing normal route with temp password
    UI->>API: GET /me/tickets (Bearer JWT tv=1)
    API->>DB: SET LOCAL org_id + load user + match tv
    API-->>UI: 403 Please change your temporary password

    SupportEmployee->>UI: Submit current_password + new_password
    UI->>API: POST /auth/change-password (Bearer JWT tv=1)
    API->>DB: Verify current pw, hash new pw, UPDATE token_version=tv+1, must_change_password=FALSE
    DB-->>API: new_tv=2
    API-->>UI: 200 fresh access_token (tv=2; old tv=1 JWT now 401)
```

#### 10C. Admin Adds Employee & Auto-Routes Waiting Tickets (`[Implemented]`)

Shows `OrgAdmin` creating `meera@orbitdesk.com` inside their tenant, releasing the DB pool during bcrypt, re-binding RLS, and retrying `route_unassigned`.

```mermaid
sequenceDiagram
    actor OrgAdmin
    participant UI as "Manager Dashboard"
    participant API as "FastAPI (manager.py + deps.py)"
    participant DB as "PostgreSQL (FORCE RLS)"

    OrgAdmin->>UI: Fill Meera details (dept=Payment, temp password)
    UI->>API: POST /manager/employees (Bearer Admin JWT)
    API->>DB: SET LOCAL org_id + verify admin + match tv
    DB-->>API: Admin context valid
    API->>DB: SELECT id, name FROM departments WHERE name='Payment' AND is_active
    DB-->>API: dept_id (then db.rollback() frees pool slot)
    API->>API: hash_password(temp_password) (CPU-only ~150ms)
    API->>DB: SET LOCAL org_id + SELECT create_employee(...)
    alt Duplicate email (23505)
        DB-->>API: IntegrityError (23505)
        API-->>UI: 409 Email already registered
    else Created
        DB-->>API: employee_id committed
        API->>DB: SET LOCAL org_id + SELECT route_unassigned(dept_id)
        alt Transient deadlock (40P01 / 55P03)
            DB-->>API: DBAPIError -> run_with_db_retry (up to 3x)
        else Success or skipped with warning
            DB-->>API: assigned_count
        end
        API-->>UI: 201 Created (employee + routed_unassigned_tickets)
    end
```

#### 10D. Automated Email Ingestion, Triage & Routing (`[DB Ready / Worker Planned]`)

Shows `Customer` sending an email, `EmailWorker` fetching from `GmailIMAP`, cleaning text, classifying via `MLService`, committing atomically in PostgreSQL, handling DB retries/DLQ, and marking `SEEN` strictly after commit.

```mermaid
sequenceDiagram
    actor Customer
    participant Gmail as "GmailIMAP (TLS 993)"
    participant Worker as "EmailWorker (worker_user)"
    participant Cleaner as "TextCleaner (cleaner.py)"
    participant ML as "MLService (predict.py + ONNX)"
    participant DB as "PostgreSQL (FORCE RLS)"

    Customer->>Gmail: Send complaint email ("UPI deducted twice")
    Worker->>DB: SELECT claim_mailbox(worker_id, '5 min')
    DB-->>Worker: mailbox creds (ciphertext) + last_uid
    Worker->>Gmail: Fetch UNSEEN messages (UID > last_uid)
    Gmail-->>Worker: Raw MIME email (message_id, headers, HTML)
    Worker->>Cleaner: clean_text(subject, html_body)
    Cleaner-->>Worker: Clean masked text (PII replaced, codes kept)
    Worker->>ML: predict_with_review(clean_text, active_depts)
    ML-->>Worker: (dept='Payment', conf=0.81, needs_review=false)
    opt Phase 10 enabled
        Worker->>ML: embed_onnx_int8(clean_text)
        ML-->>Worker: vector(384)
    end
    Worker->>DB: BEGIN + SET LOCAL org_id + SELECT ingest_email(...)
    alt Commit succeeds
        DB-->>Worker: (ticket_id, outcome='created')
        opt Phase 10 outage check
            Worker->>DB: SELECT detect_outage(ticket_id, '10 min', 0.80, 10)
            DB-->>Worker: incident_id or NULL
        end
        Worker->>Gmail: Mark message SEEN
        Worker->>DB: SELECT release_mailbox(ok=true, new_last_uid)
    else Transient 40P01 / 55P03
        DB-->>Worker: Rollback -> retry with backoff (up to 3x)
    else Poison error after retries
        DB-->>Worker: Insert/update ingestion_failures (DLQ)
        Worker->>DB: SELECT release_mailbox(ok=false, err_msg)
    end
```

#### 10E. Manager Reassigns Ticket & Resolves Outage Incident (`[DB Ready / API Planned]`)

Shows `OrgAdmin` inspecting the dashboard (including stale-version `409` optimistic lock protection) and resolving a grouped outage incident to bulk-close tickets.

```mermaid
sequenceDiagram
    actor OrgAdmin
    participant UI as "Manager Dashboard"
    participant API as "FastAPI (routers/manager.py)"
    participant DB as "PostgreSQL (FORCE RLS)"

    OrgAdmin->>UI: Open Manager Dashboard (5s polling)
    UI->>API: GET /manager/summary & /manager/employees & /manager/feed
    API->>DB: SET LOCAL org_id + read security_invoker views
    DB-->>API: Counts, orange/grey/normal cards, unattended & incidents
    API-->>UI: 200 Dashboard payload

    OrgAdmin->>UI: Reassign ticket #101 (version=2) -> Meera
    UI->>API: POST /tickets/101/reassign (to_user_id, expected_version=2)
    API->>DB: SET LOCAL org_id + SELECT assign_ticket(101, meera, admin, 'manager_reassign', 2)
    alt Stale version (another manager updated first)
        DB-->>API: SQLSTATE TK001
        API-->>UI: 409 Record modified by someone else; refresh
    else Reassigned
        DB-->>API: Ticket updated (version=3) + assignment + event logged
        API-->>UI: 200 OK
    end

    opt Mass Outage Active
        OrgAdmin->>UI: Click Resolve Incident #7
        UI->>API: POST /incidents/7/resolve
        API->>DB: SET LOCAL org_id + SELECT resolve_incident(7, admin_id)
        DB-->>API: Bulk solved N grouped tickets + incident resolved
        API-->>UI: 200 resolved_count=N
    end
```

#### 10F. Employee Solves Ticket or Transfers Wrong Dept & Triggers Feedback (`[DB Ready / API Planned]`)

Shows `SupportEmployee` toggling availability, working their assigned ticket queue, updating status, and transferring a misclassified ticket (feeding `department_corrections` for `MLService` retraining).

```mermaid
sequenceDiagram
    actor SupportEmployee
    participant UI as "Employee Dashboard"
    participant API as "FastAPI (routers/tickets.py + me.py)"
    participant DB as "PostgreSQL (FORCE RLS)"
    participant ML as "MLService (Phase 12 Retrain)"

    SupportEmployee->>UI: Toggle status -> online
    UI->>API: PATCH /me/availability (online)
    API->>DB: SET LOCAL org_id + UPDATE users SET availability='online'
    API-->>UI: 200 OK

    SupportEmployee->>UI: Open assigned ticket #101
    UI->>API: PATCH /tickets/101/status (in_progress)
    API->>DB: SET LOCAL org_id + SELECT set_ticket_status(101, 'in_progress', emp_id)
    alt Invalid transition or not assignee
        DB-->>API: SQLSTATE TK005 / TK004
        API-->>UI: 400 / 403 Safe error message
    else Updated
        DB-->>API: opened_at set + ticket_events logged
        API-->>UI: 200 OK
    end

    alt Wrong department predicted
        SupportEmployee->>UI: Click Send to Other Department (Backend)
        UI->>API: POST /tickets/101/transfer (department='Backend')
        API->>DB: SET LOCAL org_id + SELECT transfer_department(101, dept_id, emp_id)
        DB-->>API: Logs department_corrections + re-routes via pick_employee
        API-->>UI: 200 Transferred
        Note over DB,ML: Weekly job reads opted-in department_corrections
        ML->>DB: Retrain candidate & register model_versions if F1 > 0.8965
    else Ticket solved
        SupportEmployee->>UI: Click Mark Solved
        UI->>API: PATCH /tickets/101/status (solved)
        API->>DB: SET LOCAL org_id + SELECT set_ticket_status(101, 'solved', emp_id)
        DB-->>API: solved_at set + event logged
        API-->>UI: 200 OK
    end
```

---

### 11. State Machine Diagrams

#### 11A. Ticket Lifecycle (`ticket_status`)

Enforced by `tickets` CHECK constraints (`status_assignee_consistent`, `solved_has_timestamp`, `in_progress_is_opened`), `assign_ticket`, `set_ticket_status`, `transfer_department`, `detect_outage`, and `resolve_incident`.

```mermaid
stateDiagram-v2
    [*] --> unassigned: "ingest_email (no active employee)"
    [*] --> assigned: "ingest_email -> route_ticket (employee found)"

    unassigned --> assigned: "route_unassigned / assign_ticket"
    unassigned --> grouped: "detect_outage (>=10 similar)"

    assigned --> in_progress: "set_ticket_status (opened_at set)"
    assigned --> solved: "set_ticket_status (quick solve)"
    assigned --> assigned: "reassign / employee deactivated (new assignee)"
    assigned --> unassigned: "transfer_department / deactivated (no backup)"
    assigned --> grouped: "detect_outage (>=10 similar)"

    in_progress --> solved: "set_ticket_status (solved_at set)"
    in_progress --> assigned: "manager_reassign (opened_at reset)"
    in_progress --> unassigned: "transfer_department / deactivated (no backup)"

    grouped --> solved: "resolve_incident (bulk close)"

    solved --> [*]
```

#### 11B. Incident Lifecycle (`incident_status`)

Tracks mass outage incidents; `resolved_consistent` CHECK enforces that `resolved_at` is set if and only if `status = 'resolved'`.

```mermaid
stateDiagram-v2
    [*] --> open: "detect_outage creates incident"
    open --> investigating: "admin / senior begins triage"
    open --> resolved: "resolve_incident (resolved_at & resolved_by set)"
    investigating --> resolved: "resolve_incident (bulk closes grouped tickets)"
    resolved --> [*]
```

#### 11C. User Session & Lockout Lifecycle

Models account verification, forced temp-password replacement, brute-force lockout, JWT `token_version` revocation, and soft deactivation.

```mermaid
stateDiagram-v2
    [*] --> Unverified: "signup_workspace (admin)"
    [*] --> TempPasswordActive: "create_employee (verified, must_change_password=true)"

    Unverified --> Active: "verify_email (single-use SHA-256 token)"
    Active --> Locked15m: "5 consecutive login/pw failures"
    TempPasswordActive --> Locked15m: "5 consecutive login/pw failures"
    Locked15m --> Active: "15m expires or valid login resets count"

    TempPasswordActive --> Active: "change-password (must_change=false, tv+1)"
    Active --> Active: "change-password (tv+1, old JWTs 401)"

    Active --> Deactivated: "deactivate_user (is_active=false, tickets rerouted)"
    TempPasswordActive --> Deactivated: "deactivate_user"
    Deactivated --> [*]
```

#### 11D. Employee Availability State (`availability_state`)

Drives Manager Dashboard card color logic in `v_employee_load` (`normal`, `grey`, `orange`).

```mermaid
stateDiagram-v2
    [*] --> offline: "default on user creation"
    offline --> online: "PATCH /me/availability (online)"
    online --> busy: "PATCH /me/availability (busy)"
    busy --> online: "PATCH /me/availability (online)"
    online --> offline: "logout / toggle offline"
    busy --> offline: "logout / toggle offline"
    online --> offline: "deactivate_user"
    busy --> offline: "deactivate_user"
```

#### 11E. Mailbox Polling Lease & DLQ State

Prevents duplicate polling across multiple `EmailWorker` instances using `lease_until` + exponential backoff up to 1 hour.

```mermaid
stateDiagram-v2
    [*] --> IdleDue: "add_mailbox (next_poll_at <= now)"
    IdleDue --> Leased: "claim_mailbox (SKIP LOCKED, lease=+5m)"
    Leased --> IdleDue: "release_mailbox(ok=true, next=+30s)"
    Leased --> Backoff: "release_mailbox(ok=false, exp backoff <=1h)"
    Backoff --> IdleDue: "next_poll_at reached"
    Leased --> IdleDue: "worker crash -> 5m lease expires"
    IdleDue --> Disabled: "is_active=false"
    Backoff --> Disabled: "is_active=false"
```

---

## PART 3: STRUCTURE DIAGRAMS

### 12. Class Diagrams (1:1 Mapping to Every ER Table + Core Services)

> Every one of the **14 logical base tables** in the ER diagram maps directly to a domain class below. Split into 3 clean readable diagrams: **12A (Tenant, Auth & Config)**, **12B (Tickets, Incidents, History & Ops)**, and **12C (Application & ML Services)**.

#### 12A. Domain Classes — Tenant, Auth & Config (7 Tables)

```mermaid
classDiagram
    class Organization {
        +bigint id
        +text name
        +citext slug
        +bool is_active
        +bool allow_ml_training
        +timestamptz created_at
        +timestamptz updated_at
        +seedDefaults() void
    }

    class Department {
        +int id
        +bigint org_id
        +citext name
        +ticket_priority default_priority
        +bool is_active
        +timestamptz created_at
        +getDefaultPriority() ticket_priority
    }

    class User {
        +bigint id
        +bigint org_id
        +text name
        +citext email
        -text password_hash
        +user_role role
        +text post
        +int department_id
        +bool is_active
        +availability_state availability
        +timestamptz last_seen_at
        +timestamptz email_verified_at
        +bool must_change_password
        +int token_version
        -int failed_login_count
        -timestamptz locked_until
        +bigint created_by
        +timestamptz created_at
        +timestamptz updated_at
        +isOrgAdmin() bool
        +recordLogin(success) void
        +deactivate(byUserId) int
    }

    class PriorityRule {
        +int id
        +bigint org_id
        +citext keyword
        +int department_id
        +ticket_priority priority
        +bool is_active
        +matches(text, deptId) bool
    }

    class ModelVersion {
        +int id
        +text name
        +text version
        +text algorithm
        +numeric macro_f1
        +text artifact_uri
        +timestamptz trained_at
        +bool is_active
        +promote() void
    }

    class Mailbox {
        +bigint id
        +bigint org_id
        +citext email
        +text display_name
        +text imap_host
        +int imap_port
        +text imap_username
        -bytea password_ciphertext
        +smallint key_version
        +bool is_active
        +bigint uidvalidity
        +bigint last_uid
        +timestamptz next_poll_at
        +timestamptz lease_until
        +text leased_by
        +timestamptz last_polled_at
        +text last_error
        +int consecutive_failures
        +bigint created_by
        +claim(workerId, lease) bool
        +release(workerId, ok, err) bool
    }

    class EmailVerificationToken {
        +bigint id
        +bigint org_id
        +bigint user_id
        -bytea token_hash
        +timestamptz expires_at
        +timestamptz used_at
        +timestamptz created_at
        +consume() bool
    }

    Organization "1" *-- "1..*" Department : owns
    Organization "1" *-- "1..*" User : contains
    Organization "1" *-- "0..*" PriorityRule : configures
    Organization "1" *-- "0..*" Mailbox : owns
    Organization "1" *-- "0..*" EmailVerificationToken : scopes
    Department "0..1" <-- "0..*" User : assigns
    Department "0..1" <-- "0..*" PriorityRule : specializes
    User "0..1" <-- "0..*" User : created_by
    User "0..1" <-- "0..*" Mailbox : created_by
    User "1" *-- "0..*" EmailVerificationToken : verifies
```

#### 12B. Domain Classes — Tickets, Incidents, History & Operations (7 Tables)

```mermaid
classDiagram
    class Incident {
        +bigint id
        +bigint org_id
        +text title
        +int department_id
        +incident_status status
        +bigint assigned_to
        +timestamptz created_at
        +timestamptz resolved_at
        +bigint resolved_by
        +resolve(byAdminId) int
    }

    class Ticket {
        +bigint id
        +bigint org_id
        +bigint mailbox_id
        +citext sender_email
        +text sender_name
        +text subject
        +vector384 embedding
        +int department_id
        +int predicted_department_id
        +real confidence
        +int model_version_id
        +bool needs_review
        +ticket_priority priority
        +ticket_status status
        +bigint assigned_to
        +timestamptz assigned_at
        +timestamptz opened_at
        +timestamptz solved_at
        +bigint incident_id
        +int version
        +timestamptz created_at
        +timestamptz updated_at
        +assign(toUserId, by, reason, expectedVer) void
        +setStatus(newStatus, actorId) void
        +transferDepartment(newDeptId, actorId) bigint
        +route() bigint
    }

    class TicketMessage {
        +bigint id
        +bigint org_id
        +bigint ticket_id
        +text message_id
        +text in_reply_to
        +message_direction direction
        +citext from_email
        +text subject
        +text body_raw
        +text body_clean
        +timestamptz received_at
        +timestamptz created_at
    }

    class TicketAssignment {
        +bigint id
        +bigint org_id
        +bigint ticket_id
        +bigint from_user_id
        +bigint to_user_id
        +bigint assigned_by
        +assignment_reason reason
        +timestamptz created_at
    }

    class TicketEvent {
        +bigint id
        +bigint org_id
        +bigint ticket_id
        +bigint actor_id
        +event_type event_type
        +jsonb payload
        +timestamptz created_at
    }

    class DepartmentCorrection {
        +bigint id
        +bigint org_id
        +bigint ticket_id
        +int predicted_department_id
        +int corrected_department_id
        +bigint corrected_by
        +int used_in_model_id
        +timestamptz created_at
    }

    class IngestionFailure {
        +bigint id
        +bigint org_id
        +bigint mailbox_id
        +text message_id
        +text error
        +text raw_payload
        +int attempts
        +timestamptz first_failed_at
        +timestamptz last_failed_at
        +timestamptz resolved_at
    }

    Incident "0..1" o-- "0..*" Ticket : groups
    Ticket "1" *-- "1..*" TicketMessage : stores
    Ticket "1" *-- "0..*" TicketAssignment : tracks
    Ticket "1" *-- "1..*" TicketEvent : audits
    Ticket "1" o-- "0..*" DepartmentCorrection : corrects
    Mailbox "0..1" <-- "0..*" Ticket : ingests
    Mailbox "0..1" <-- "0..*" IngestionFailure : records
    ModelVersion "0..1" <-- "0..*" Ticket : predicted_by
    ModelVersion "0..1" <-- "0..*" DepartmentCorrection : used_in
    Department "1" <-- "0..*" Ticket : routes_to
    Department "1" <-- "0..*" Incident : owns
    User "0..1" <-- "0..*" Ticket : assigned_to
    User "0..1" <-- "0..*" Incident : resolves
    User "0..1" <-- "0..*" TicketAssignment : actor
    User "0..1" <-- "0..*" TicketEvent : actor
    User "1" <-- "0..*" DepartmentCorrection : corrected_by
```

#### 12C. Application, Security & ML Service Classes (`[Implemented]`)

Captures the implemented Python runtime classes and modules (`_EmailLockCache`, `auth`, `deps`, `db`, `ml.predict`, and planned worker components).

```mermaid
classDiagram
    class EmailLockCache {
        -int _max_entries
        -OrderedDict~str,datetime~ _entries
        -Lock _guard
        +get_active_lock(email_key) datetime
        +set(email_key, locked_until) void
    }

    class AuthToolkit {
        +str JWT_SECRET
        +str JWT_ALGORITHM
        +int ACCESS_TOKEN_EXPIRE_HOURS
        -str _DUMMY_BCRYPT_HASH
        +hash_password(password) str
        +verify_password(plain, hash) bool
        +verify_dummy_password() void
        +create_access_token(user_id, org_id, role, email, tv) str
        +decode_token(token) dict
    }

    class DatabaseGatekeeper {
        +Engine engine
        +sessionmaker SessionLocal
        -dict _SAFE_DB_ERRORS
        +get_db() Generator~Session~
        +set_org_context(db, org_id) void
        +run_with_db_retry(db, fn, max_attempts) Any
        +raise_safe_db_http_error(exc) void
    }

    class SecurityDependencies {
        +HTTPBearer bearer_scheme
        +get_authenticated_user(creds, db) dict
        +get_current_user(user) dict
        +require_admin(user) dict
        +require_employee(user) dict
    }

    class MLPredictor {
        +Path MODEL_PATH
        +Path METRICS_PATH
        +float DEFAULT_REVIEW_THRESHOLD
        +int MIN_KNOWN_TOKENS_FOR_AUTO
        -_load_model() Pipeline
        -_load_default_threshold() float
        -_count_known_tokens(model, text) int
        +predict(text) tuple~str,float~
        +predict_with_review(text, threshold, allowed_depts) tuple~str,float,bool~
    }

    class TextCleaner {
        <<planned>>
        +clean_text(subject, raw_body) str
        +mask_pii(text) str
    }

    class ImapEmailWorker {
        <<planned>>
        +poll_once() void
        +process_mail(mailbox, raw_msg) void
    }

    SecurityDependencies ..> AuthToolkit : decodes JWT
    SecurityDependencies ..> DatabaseGatekeeper : sets RLS org_id
    EmailLockCache <-- SecurityDependencies : optional check
    ImapEmailWorker ..> TextCleaner : cleans MIME
    ImapEmailWorker ..> MLPredictor : classifies
    ImapEmailWorker ..> DatabaseGatekeeper : persists atomically
```

---

### 13. ER Diagram (All 14 Base Tables + Composite Tenant Keys)

Exact reflection of `backend/db/schema_mt.sql` (note: `ticket_events` is physically RANGE-partitioned into `ticket_events_default` and monthly `ticket_events_YYYY_MM` partitions, yielding 17 physical tables/partitions total).

```mermaid
erDiagram
    organizations {
        bigint id PK
        text name
        citext slug UK
        boolean is_active
        boolean allow_ml_training
        timestamptz created_at
        timestamptz updated_at
    }
    departments {
        int id PK
        bigint org_id FK
        citext name UK
        ticket_priority default_priority
        boolean is_active
        timestamptz created_at
    }
    users {
        bigint id PK
        bigint org_id FK
        text name
        citext email UK
        text password_hash
        user_role role
        text post
        int department_id FK
        boolean is_active
        availability_state availability
        timestamptz last_seen_at
        timestamptz email_verified_at
        boolean must_change_password
        int token_version
        int failed_login_count
        timestamptz locked_until
        bigint created_by FK
        timestamptz created_at
        timestamptz updated_at
    }
    priority_rules {
        int id PK
        bigint org_id FK
        citext keyword
        int department_id FK
        ticket_priority priority
        boolean is_active
    }
    model_versions {
        int id PK
        text name
        text version
        text algorithm
        numeric macro_f1
        text artifact_uri
        timestamptz trained_at
        boolean is_active
    }
    mailboxes {
        bigint id PK
        bigint org_id FK
        citext email UK
        text display_name
        text imap_host
        int imap_port
        text imap_username
        bytea password_ciphertext
        smallint key_version
        boolean is_active
        bigint uidvalidity
        bigint last_uid
        timestamptz next_poll_at
        timestamptz lease_until
        text leased_by
        timestamptz last_polled_at
        text last_error
        int consecutive_failures
        bigint created_by FK
    }
    email_verification_tokens {
        bigint id PK
        bigint org_id FK
        bigint user_id FK
        bytea token_hash UK
        timestamptz expires_at
        timestamptz used_at
        timestamptz created_at
    }
    incidents {
        bigint id PK
        bigint org_id FK
        text title
        int department_id FK
        incident_status status
        bigint assigned_to FK
        timestamptz created_at
        timestamptz resolved_at
        bigint resolved_by FK
    }
    tickets {
        bigint id PK
        bigint org_id FK
        bigint mailbox_id FK
        citext sender_email
        text sender_name
        text subject
        vector_384 embedding
        int department_id FK
        int predicted_department_id FK
        real confidence
        int model_version_id FK
        boolean needs_review
        ticket_priority priority
        ticket_status status
        bigint assigned_to FK
        timestamptz assigned_at
        timestamptz opened_at
        timestamptz solved_at
        bigint incident_id FK
        int version
        timestamptz created_at
        timestamptz updated_at
    }
    ticket_messages {
        bigint id PK
        bigint org_id FK
        bigint ticket_id FK
        text message_id UK
        text in_reply_to
        message_direction direction
        citext from_email
        text subject
        text body_raw
        text body_clean
        timestamptz received_at
        timestamptz created_at
    }
    ticket_assignments {
        bigint id PK
        bigint org_id FK
        bigint ticket_id FK
        bigint from_user_id FK
        bigint to_user_id FK
        bigint assigned_by FK
        assignment_reason reason
        timestamptz created_at
    }
    ticket_events {
        bigint id PK
        timestamptz created_at PK
        bigint org_id FK
        bigint ticket_id FK
        bigint actor_id FK
        event_type event_type
        jsonb payload
    }
    department_corrections {
        bigint id PK
        bigint org_id FK
        bigint ticket_id FK
        int predicted_department_id FK
        int corrected_department_id FK
        bigint corrected_by FK
        int used_in_model_id FK
        timestamptz created_at
    }
    ingestion_failures {
        bigint id PK
        bigint org_id FK
        bigint mailbox_id FK
        text message_id
        text error
        text raw_payload
        int attempts
        timestamptz first_failed_at
        timestamptz last_failed_at
        timestamptz resolved_at
    }

    organizations ||--o{ departments : "has"
    organizations ||--o{ users : "employs"
    organizations ||--o{ priority_rules : "defines"
    organizations ||--o{ mailboxes : "connects"
    organizations ||--o{ email_verification_tokens : "scopes"
    organizations ||--o{ incidents : "tracks"
    organizations ||--o{ tickets : "owns"
    organizations ||--o{ ticket_messages : "owns"
    organizations ||--o{ ticket_assignments : "owns"
    organizations ||--o{ ticket_events : "owns"
    organizations ||--o{ department_corrections : "owns"
    organizations ||--o{ ingestion_failures : "logs"

    departments |o--o{ users : "groups"
    departments |o--o{ priority_rules : "scopes"
    departments ||--o{ incidents : "owns"
    departments ||--o{ tickets : "assigned_dept"
    departments ||--o{ tickets : "predicted_dept"
    departments ||--o{ department_corrections : "predicted_or_corrected"

    users ||--o{ email_verification_tokens : "verifies"
    users |o--o{ users : "created_by"
    users |o--o{ mailboxes : "created_by"
    users |o--o{ tickets : "assigned_to"
    users |o--o{ incidents : "assigned_or_resolved"
    users |o--o{ ticket_assignments : "from_to_by"
    users |o--o{ ticket_events : "actor"
    users ||--o{ department_corrections : "corrected_by"

    model_versions |o--o{ tickets : "scores"
    model_versions |o--o{ department_corrections : "consumed_by"

    mailboxes |o--o{ tickets : "receives"
    mailboxes |o--o{ ingestion_failures : "fails_on"

    incidents |o--o{ tickets : "groups"

    tickets ||--|{ ticket_messages : "contains"
    tickets ||--o{ ticket_assignments : "records"
    tickets ||--o{ ticket_events : "emits"
    tickets ||--o{ department_corrections : "feedback_for"
```

---

### 14. Component Diagram

High-level runtime components showing frontend, backend API, background worker, ML modules, PostgreSQL + `pgvector`, and external services.

```mermaid
flowchart LR
    subgraph Client["Client Layer (Phase 9)"]
        SPA["React + Vite + Tailwind + Recharts (5s Polling)"]
    end

    subgraph Backend["FastAPI Backend (app_user)"]
        Main["main.py (health, signup, verify, resend)"]
        Login["login.py (LRU Cache + Semaphore + JWT tv)"]
        Mgr["manager.py (Admin Routes)"]
        Tkt["routers/tickets.py & me.py (Phase 8)"]
        Deps["deps.py + auth.py + db.py"]
    end

    subgraph Worker["Background Email Worker (worker_user, Phases 3-7, 10)"]
        Sched["APScheduler (30s poll)"]
        ImapW["imap_worker.py + pipeline.py"]
        Clean["cleaner.py (BeautifulSoup + Regex PII)"]
        Outage["outage.py (MiniLM ONNX INT8, Phase 10)"]
    end

    subgraph ML["ML Module (Phase 2 Implemented)"]
        Pred["ml/predict.py (lru_cache + Guards)"]
        Artifact[("ml/artifacts/model.pkl (83.1 KB)")]
        Train["ml/prepare_data.py + train.py + retrain.py"]
    end

    subgraph Data["Data Layer"]
        PG[("PostgreSQL 16 + pgvector + citext (FORCE RLS, 17 tbls/parts, 6 views)")]
    end

    subgraph Ext["External Services"]
        Gmail["GmailIMAP (TLS 993)"]
        EmailP["EmailProvider (SMTP / Resend API)"]
        Colab["Google Colab T4 GPU (Phase 11 DistilBERT)"]
    end

    SPA -- "HTTPS REST + Bearer JWT" --> Main
    SPA -- "HTTPS REST + Bearer JWT" --> Login
    SPA -- "HTTPS REST + Bearer JWT" --> Mgr
    SPA -- "HTTPS REST + Bearer JWT" --> Tkt
    Main --> Deps
    Login --> Deps
    Mgr --> Deps
    Tkt --> Deps
    Deps -- "SQLAlchemy Pool (10+10)" --> PG
    Main --> EmailP

    Sched --> ImapW
    ImapW -- "IMAP TLS 993" --> Gmail
    ImapW --> Clean
    ImapW --> Pred
    ImapW --> Outage
    Pred --> Artifact
    ImapW -- "worker_user (SKIP LOCKED)" --> PG
    Train --> Artifact
    Train -. "reads opted-in corrections" .-> PG
    Colab -. "Phase 11 eval" .-> Train
```

---

### 15. Package Diagram

Shows how the codebase is partitioned into clean cohesive modules (distinguishing implemented packages from planned packages).

```mermaid
flowchart TD
    subgraph Root["Q-RES Repository"]
        subgraph BackendPkg["backend/ [Implemented]"]
            AppPkg["backend/app/ (main, login, manager, db, auth, deps)"]
            DbPkg["backend/db/ (schema_mt.sql, smoke_test_mt.sql)"]
        end

        subgraph MLPkg["ml/ [Implemented]"]
            MLCode["__init__.py, predict.py, prepare_data.py, train.py"]
            MLData["ml/data/ (raw.csv*, synthetic, clean, train, val, test)"]
            MLArt["ml/artifacts/ (model.pkl*)"]
            MLRep["ml/reports/ (metrics.json, confusion_matrix.png)"]
        end

        subgraph WorkerPkg["worker/ [Planned Phases 3-7, 10]"]
            WCode["cleaner.py, imap_worker.py, pipeline.py, outage.py, main.py"]
        end

        subgraph FrontendPkg["frontend/ [Planned Phase 9]"]
            FCode["src/pages/ (Login, ManagerDashboard, EmployeeDashboard)"]
        end

        subgraph TestsPkg["tests/ [Planned Phases 3-13]"]
            TCode["test_cleaner.py, test_priority.py, test_routing.py, test_outage.py"]
        end
    end

    AppPkg --> DbPkg
    WorkerPkg --> MLPkg
    WorkerPkg --> AppPkg
    FrontendPkg ..> AppPkg : REST API
    TestsPkg --> WorkerPkg
    TestsPkg --> AppPkg
    TestsPkg --> MLPkg
```

*(Note: `*` indicates files excluded from Git via `.gitignore`.)*

---

### 16. Deployment Diagram

Shows **both** current local development and the free-tier beta / scaled production topologies, highlighting network boundaries and RAM budgets.

```mermaid
flowchart TB
    subgraph Internet["Public Internet / External"]
        UserBrowser["Admin / Employee Browser"]
        CustMail["Customer Mail Client"]
        GmailSrv["Gmail IMAP Server (port 993 TLS)"]
        MailAPI["EmailProvider (SMTP / Resend HTTPS)"]
        ColabGPU["Google Colab T4 GPU (Offline Phase 11 Only)"]
    end

    subgraph Edge["TLS Edge / Hosting Boundary (Render Free Beta -> Paid Scale)"]
        FrontendHost["Static SPA Host (Vercel / Render Static CDN)"]
        subgraph APIC["Web Service Container (512 MB Free / 1-2 GB Paid)"]
            Uvicorn["Uvicorn + FastAPI (~150 MB RAM)"]
            PredictMod["ml/predict.py + model.pkl (83.1 KB)"]
        end
        subgraph WorkerC["Background Worker Container (Separate at Scale)"]
            APSched["APScheduler + imap_worker.py"]
            ONNX["MiniLM ONNX INT8 (~23 MB, Phase 10)"]
        end
    end

    subgraph PrivateNet["Database Boundary (Docker Local / Managed Postgres)"]
        PGNode[("qres-postgres (pgvector/pgvector:pg16, port 5432, max 100 conns)")]
        PgBouncer["PgBouncer Pooler (Scale >1000 users)"]
    end

    UserBrowser -- "HTTPS 443" --> FrontendHost
    UserBrowser -- "HTTPS 443 REST + JWT" --> Uvicorn
    CustMail --> GmailSrv
    Uvicorn --> PredictMod
    Uvicorn -- "HTTPS" --> MailAPI
    Uvicorn -- "TLS / Pool (10+10)" --> PgBouncer
    APSched -- "IMAP TLS 993" --> GmailSrv
    APSched --> ONNX
    APSched -- "worker_user" --> PgBouncer
    PgBouncer --> PGNode
    ColabGPU -. "Offline model artifacts only" .-> Uvicorn
```

---

## PART 4: DATA AND SYSTEM FLOW

### 17. Data Flow Diagrams (DFD Level 0 & Level 1)

#### 17A. DFD Level 0 (Context Diagram)

Single high-level black-box view showing every external entity exchanging data with Qres.

```mermaid
flowchart LR
    Customer["Customer"] -- "Complaint email / reply" --> QRES(("0. Qres Platform"))
    Gmail["GmailIMAP"] -- "UNSEEN MIME emails" --> QRES
    QRES -- "SEEN flags" --> Gmail
    Admin["OrgAdmin"] -- "Signup, login, employees, rules, reassign, resolve" --> QRES
    QRES -- "JWT, KPIs, alerts, ticket feed" --> Admin
    Emp["SupportEmployee"] -- "Login, status, availability, dept transfer" --> QRES
    QRES -- "JWT, assigned ticket queue" --> Emp
    QRES -- "Verification link payload" --> EP["EmailProvider"]
    EP -- "Verification email" --> Admin
```

#### 17B. DFD Level 1 (Core Processes & Data Stores)

Breaks Qres into its 6 core processes and 4 logical data stores.

```mermaid
flowchart LR
    Admin["OrgAdmin"]
    Emp["SupportEmployee"]
    Gmail["GmailIMAP"]
    EP["EmailProvider"]

    P1(("1. Auth & Onboarding"))
    P2(("2. Email Ingestion & Cleaning"))
    P3(("3. ML Classify & Priority"))
    P4(("4. Routing & Outage Grouping"))
    P5(("5. Ticket & Dashboard API"))
    P6(("6. Feedback & Retraining"))

    D1[("D1: Tenant & Auth Tables")]
    D2[("D2: Tickets, Messages, Incidents")]
    D3[("D3: Audit, DLQ & Corrections")]
    D4[("D4: model.pkl & metrics.json")]

    Admin --> P1
    Emp --> P1
    P1 --> EP
    P1 <--> D1

    Gmail --> P2
    P2 --> P3
    P2 -. "failures" .-> D3
    P2 --> D1

    P3 <--> D4
    P3 --> D1
    P3 --> P4

    P4 <--> D1
    P4 <--> D2
    P4 --> D3
    P4 -. "mark SEEN post-commit" .-> Gmail

    Admin --> P5
    Emp --> P5
    P5 <--> D1
    P5 <--> D2
    P5 --> D3

    D3 -. "opted-in corrections" .-> P6
    P6 --> D4
```

---

### 18. Data / ML Pipeline Diagram (`[Phase 2 Implemented, Phases 10–12 Planned]`)

Documents the complete ML lifecycle from raw public/synthetic data collection through monitoring and gated retraining.

```mermaid
flowchart LR
    subgraph Raw["1. Data Collection"]
        Bitext["ml/data/raw.csv (Bitext 26,872 rows)"]
        Synth["ml/data/synthetic.csv (1,200 audited rows)"]
        Feedback[("department_corrections (allow_ml_training=TRUE)")]
    end

    subgraph Prep["2. Cleaning & Split (prepare_data.py)"]
        Map["18-intent filter -> 5 exact DB depts"]
        Norm["Strip {{...}} & #ID; keep 500/503/2FA"]
        Bal["Round-robin 450/dept + drop dupes/conflicts"]
        Clean[("clean.csv (2,250)")]
        Split["Stratified 70/15/15 + assert isdisjoint()"]
    end

    subgraph Train["3. Feature & Model Training (train.py)"]
        SW["SAFE_STOP_WORDS (drop the/on/our, keep not/no/never)"]
        TFIDF["TfidfVectorizer(ngram=(1,1), sublinear_tf, min_df=2)"]
        LR["LogisticRegression(alpha=1.0, balanced)"]
        Val["val.csv (337): train-val gap + threshold=0.40"]
    end

    subgraph Eval["4. Sealed Eval & Artifacts"]
        Test["test.csv (338) ONE-TIME Exam"]
        MJson["metrics.json (Macro-F1=0.8965, 0.205ms)"]
        CMPng["confusion_matrix.png"]
        Pkl["model.pkl (83.1 KB)"]
    end

    subgraph Deploy["5. Serving & Monitoring"]
        Pred["ml/predict.py (lru_cache + active depts + nnz>=2)"]
        Mon["Track needs_review rate & dept corrections"]
        Gate{"Phase 12: New F1 > Active F1?"}
    end

    Bitext --> Map
    Synth --> Bal
    Feedback -. "Phase 12" .-> Bal
    Map --> Norm --> Bal --> Clean --> Split
    Split --> SW --> TFIDF --> LR --> Val
    Val --> Test --> MJson
    Test --> CMPng
    LR --> Pkl --> Pred --> Mon
    Mon -. "corrections" .-> Feedback
    Test -. "Phase 12 gate" .-> Gate
    Gate -- "Yes" --> Pkl
```

---

### 19. API Design Table

| Endpoint | Method | Status | Request Body / Query | Success Response | Auth / Role | Error Codes |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `/health` | `GET` | Implemented | — | `200 {"status":"ok"}` | Public (`async`) | — |
| `/auth/signup-workspace` | `POST` | Implemented | `{org_name, slug, admin_name, email, password}` | `201 {org_id, user_id, message, [dev_verify_token]}` | Public | `400`, `409` (`23505`), `422`, `503`, `504` |
| `/auth/verify-email` | `POST` | Implemented | `{token}` | `200 {verified:true, user_id}` | Public | `400`, `422`, `503`, `504` |
| `/auth/resend-verification` | `POST` | Implemented | `{email}` | `200 {message, [dev_verify_token]}` *(anti-enum)* | Public | `422`, `503`, `504` |
| `/auth/login` | `POST` | Implemented | `{email, password}` | `200 {access_token, token_type, must_change_password, user}` | Public | `401`, `403` (unverified), `422`, `429` (lock/burst), `503`, `504` |
| `/auth/change-password` | `POST` | Implemented | `{current_password, new_password}` | `200 {message, must_change_password:false, access_token}` | `get_authenticated_user` *(allows temp pw)* | `400`, `401`, `422`, `429`, `503`, `504` |
| `/manager/employees` | `POST` | Implemented | `{name, email, post, department, password}` | `201 {id, org_id, name, email, post, department, routed_unassigned_tickets}` | `require_admin` | `400`, `401`, `403`, `409` (`23505`), `422`, `503`, `504` |
| `/manager/summary` | `GET` | Planned (Ph 8) | — | `200 {total, done, pending, unassigned, grouped, needs_review, open_incidents}` | `require_admin` | `401`, `403`, `503`, `504` |
| `/manager/employees` | `GET` | Planned (Ph 8) | — | `200 [{id, name, post, dept, availability, pending, load_points, done, card_state}]` | `require_admin` | `401`, `403`, `503`, `504` |
| `/manager/feed` | `GET` | Planned (Ph 8) | `?tab=all|unattended|incidents|solved&limit=&cursor=` | `200 [{ticket summary fields, version, reason}]` | `require_admin` | `401`, `403`, `503`, `504` |
| `/manager/departments` | `POST` / `PATCH` | Planned (Ph 8) | `{name, default_priority, is_active, [keywords]}` | `201/200 {id, name, default_priority, is_active}` | `require_admin` | `400`, `401`, `403`, `409`, `422` |
| `/manager/mailboxes` | `POST` / `GET` | Planned (Ph 8) | `{email, display_name, imap_host, imap_port, imap_username, app_password}` | `201 {id, email, is_active}` *(never returns ciphertext)* | `require_admin` | `400`, `401`, `403`, `409`, `422` |
| `/tickets/{id}/reassign` | `POST` | Planned (Ph 8) | `{to_user_id, expected_version}` | `200 {ticket_id, assigned_to, version}` | `require_admin` | `400` (`TK002`/`TK003`), `401`, `403` (`TK004`), `404` (`TK006`), `409` (`TK001`) |
| `/incidents/{id}/resolve` | `POST` | Planned (Ph 10) | — | `200 {incident_id, bulk_solved_count}` | `require_admin` | `401`, `403` (`TK004`), `404` (`TK006`) |
| `/me/tickets` | `GET` | Planned (Ph 8) | `?status=` | `200 [{id, subject, priority, status, opened_at, version}]` | `require_employee` | `401`, `403`, `503`, `504` |
| `/me/availability` | `PATCH` | Planned (Ph 8) | `{availability: online|busy|offline}` | `200 {availability}` | `get_current_user` | `401`, `403`, `422` |
| `/tickets/{id}/status` | `PATCH` | Planned (Ph 8) | `{status: in_progress|solved}` | `200 {id, status, opened_at, solved_at}` | `get_current_user` | `400` (`TK005`), `401`, `403` (`TK004`), `404` (`TK006`) |
| `/tickets/{id}/transfer` | `POST` | Planned (Ph 8) | `{department_id}` | `200 {ticket_id, department_id, new_assignee}` | `get_current_user` | `400` (`TK002`), `401`, `403` (`TK004`), `404` (`TK006`) |

---

### 20. Authentication & Authorization Flow (5-Layer RLS Guard)

Illustrates every security gate from incoming `Authorization: Bearer <jwt>` header down to PostgreSQL row isolation.

```mermaid
flowchart TD
    Req["Incoming Protected API Request"] --> Extract["HTTPBearer extracts JWT token"]
    Extract --> Decode["auth.decode_token(): Verify HS256 sig, exp, token_type='access', sub/org_id/tv"]
    Decode --> SigOK{"JWT valid?"}
    SigOK -- "No" --> E401A["401 Invalid or expired token"]

    SigOK -- "Yes" --> L1["L1: set_org_context(db, org_id) -> SET LOCAL app.current_org_id"]
    L1 --> L2["L2: FORCE RLS enforces org_id = app_org_id() (fail-closed)"]
    L2 --> Load["Load user JOIN organizations (retry on 40P01/55P03)"]
    Load --> Active{"User & Org active?"}
    Active -- "No" --> E401B["401 User or organization is inactive"]
    Active -- "Yes" --> TV{"DB token_version == JWT tv?"}
    TV -- "No" --> E401C["401 Session expired (revoked by password change)"]
    TV -- "Yes" --> Ver{"email_verified_at IS NOT NULL?"}
    Ver -- "No" --> E403A["403 Email not verified"]
    Ver -- "Yes" --> RouteType{"Route is /auth/change-password?"}
    RouteType -- "Yes" --> AllowCP["Proceed to change_password"]
    RouteType -- "No" --> MCP{"must_change_password = TRUE?"}
    MCP -- "Yes" --> E403B["403 Change temporary password first"]
    MCP -- "No" --> Role{"Role Guard (require_admin / require_employee)"}
    Role -- "Mismatch" --> E403C["403 Insufficient role permission"]
    Role -- "Match" --> DBGuards["L3 Composite FK (org_id,id) + L4 Context Functions + L5 Least-Privilege Roles"]
    DBGuards --> OK["200/201 Scoped Response"]
```

---

## PART 5: OPERATIONS

### 21. Error Handling & Edge-Case Table

| Failure / Edge Case | Detection / SQLSTATE | System Reaction | What the User Sees |
| :--- | :--- | :--- | :--- |
| Blank whitespace name (`"   "`) | Pydantic `StringConstraints(strip_whitespace=True, min_length=1)` | Rejects before DB hit | `422` Validation error |
| Password >72 UTF-8 bytes (emojis/Hindi) | `NewPasswordStr` `_check_bcrypt_byte_limit` | Prevents silent bcrypt truncation | `422` Password cannot exceed 72 bytes |
| Duplicate slug or email on signup / employee add | `IntegrityError` (`pgcode == 23505`) | Transaction rolled back cleanly | `409` Already exists |
| Non-unique `CHECK` / `FK` failure | `IntegrityError` (`pgcode != 23505`) | Passed to `raise_safe_db_http_error()` (never fake 409) | `400` Safe generic message |
| Unknown email login | `auth_lookup_user` returns NULL | Runs dummy bcrypt (~150ms, 0 DB held) | `401` Invalid email or password |
| 5 failed logins / password checks | `record_login` sets `locked_until=+15m` | Cached in `_EmailLockCache` (O(1) LRU, 10k max) | `429` Account temporarily locked |
| 20 concurrent login flood for same email | 256-bucket `BoundedSemaphore(5)` | Queues <=5; rejects overflow & re-checks cache | `429` Too many concurrent attempts |
| Stale ticket reassignment | Trigger bumps `version`; `TK001` | Transaction aborted cleanly | `409` Record modified; refresh & retry |
| Invalid ticket state transition | `set_ticket_status` raises `TK005` | No partial update | `400` Invalid ticket status transition |
| Employee tries manager endpoint / other ticket | `require_admin` / `TK004` | Denied immediately | `403` Permission denied |
| Remove/deactivate last active admin | `trg_keep_one_admin` raises `TK011` | Row lock on org serializes check | `400` Cannot remove last active admin |
| Modify/delete audit history | `trg_append_only` raises `TK009` | Rejected on `ticket_events`, `assignments`, `messages` | `403` Audit history immutable |
| Deadlock or lock timeout | SQLSTATE `40P01` / `55P03` | `run_with_db_retry` (3 attempts, jitter backoff) | Transparent retry or `503` System busy |
| Slow query timeout | Postgres `statement_timeout=10s` (`57014`) | Statement aborted safely | `504` Request took too long |
| Missing `app.current_org_id` | `require_org()` raises `TK010` / RLS 0 rows | Fail-closed (zero leak) | `500` Missing tenant context |
| Duplicate email UID / crash before `SEEN` | `lock_message` + `UNIQUE (org_id, message_id)` | Returns `outcome='duplicate'`, no extra ticket | No duplicate ticket created |
| Poison email fails worker parsing/DB | Worker `try/except` | Logs row in `ingestion_failures` (DLQ) | Other emails keep flowing unaffected |
| Gmail IMAP unreachable | Connection exception | `release_mailbox(p_ok=false)` exponential backoff <=1h | Admin sees `last_error` in mailbox status |
| Email with <2 known ML words or low conf | `predict_with_review` (`.nnz < 2` or `<0.40`) | Sets `needs_review=True` | Ticket routed + review badge on dashboard |
| Email best dept turned OFF for tenant | `inactive_top_conflict` in `predict.py` | Prevents inflated fake confidence; flags review | Manager reviews & assigns manually |

---

### 22. Testing Plan

| Test Layer | Scope / Files | Key Cases & Verification | Metrics / Pass Gate |
| :--- | :--- | :--- | :--- |
| **DB Smoke & RLS Tests** `[Done]` | `backend/db/smoke_test_mt.sql` | Cross-tenant isolation (0 rows leaked), composite FK rejection, append-only audit (`TK009`), last-admin (`TK011`), advisory lock routing | All SQL assertions pass cleanly |
| **Auth & Concurrency E2E** `[Done]` | FastAPI `/docs` + stress script | Signup -> verify -> resend (60s cooldown, anti-enum) -> 25 concurrent logins -> 5-fail `429` LRU lock -> temp-pw `403` -> `change-password` `tv+1` old JWT `401` -> admin adds employee | Zero 500s, zero pool leaks, `<1s` `/health` during bcrypt burst |
| **ML Evaluation & Sanity** `[Done]` | `ml/prepare_data.py`, `ml/train.py`, `ml/predict.py` | `assert isdisjoint()` zero leakage, `train-val` gap check, top words audit, 8 tricky human emails, `predict()` / `predict_with_review()` live checks | **`test Macro-F1 = 0.8965`**, **`Acc = 0.8964`**, **`0.205 ms/email`**, **`83.1 KB`** |
| **Unit Tests** `[Planned]` | `tests/test_cleaner.py`, `tests/test_priority.py` | HTML stripping, reply/signature removal, `<EMAIL>`/`<PHONE>`/`<URL>` mask, preserve `500/503/2FA`, 10 priority cases (`hacked -> P0`, `button color -> P3`) | 100% pass in `pytest` |
| **Integration & Concurrency** `[Planned]` | `tests/test_routing.py`, `tests/test_outage.py` | 3 employees + 30 concurrent tickets -> ~10 each; 15 similar outage mails -> 1 Incident with 0 individual assignments; `resolve_incident` bulk-closes | Even distribution, 0 deadlocks, atomic rollback verified |
| **End-to-End Pipeline** `[Planned]` | Real Gmail test inbox -> Postgres -> React UI | Send 10 diverse real mails -> verify DB row, dept, priority, assignee, `SEEN` flag, 5s UI refresh, reassign & solve | Arrival-to-dashboard `< 60s`, 0 duplicates |
| **Load & Stress Test** `[Planned Ph 13]` | `locustfile.py` | Simulate `100 tickets/min` + dashboard polling + concurrent login burst | P95 latency `< 500ms`, 0 dropped tickets, pool healthy |

---

### 23. CI/CD and Release Workflow Diagram (`[Planned Phase 13]`)

Automated build, verification, security hygiene, and deployment pipeline triggered on every Git push / PR.

```mermaid
flowchart LR
    Dev["Developer Push / PR to main"] --> GHA["GitHub Actions CI"]
    GHA --> Lint["Syntax & Secret Scan (no .env / .pkl / raw.csv committed)"]
    Lint --> PyTest["Run pytest (cleaner, priority, routing, predict)"]
    PyTest --> DBSmoke["Spin pgvector:pg16 service -> Run schema_mt.sql + smoke_test_mt.sql"]
    DBSmoke --> Build["Docker Build (backend + worker + frontend Vite build)"]
    Build --> Pass{"All checks green?"}
    Pass -- "No" --> Fail["Block merge & notify developer"]
    Pass -- "Yes" --> Merge["Merge to main"]
    Merge --> DeployFE["Deploy Static Frontend (Vercel / Render Static)"]
    Merge --> DeployAPI["Deploy FastAPI Web Service (Render, APP_ENV=production)"]
    Merge --> DeployW["Deploy Email Worker Service (Render / VPS)"]
    DeployAPI --> Smoke["GET /health check -> 200 ok"]
```

---

### 24. Monitoring, Logging, and Maintenance Flow

Covers runtime observability, scheduled database maintenance, DLQ triage, and weekly ML drift checks.

```mermaid
flowchart TD
    subgraph Runtime["Live Runtime Signals"]
        Health["GET /health uptime ping (external monitor)"]
        AppLogs["Structured server logs (SQLSTATE, route_unassigned skips, 429 bursts)"]
        MailHealth["mailboxes table (last_polled_at, consecutive_failures, last_error)"]
        DLQ["ingestion_failures (unresolved poison mails)"]
        Views["Dashboard views (v_unattended_tickets, v_dept_all_offline, open_incidents)"]
    end

    subgraph Alerts["Operational Triggers"]
        A1["consecutive_failures >= 3 -> Check Gmail App Password / IMAP"]
        A2["Unresolved DLQ row -> Inspect raw_payload, fix bug, mark resolved_at"]
        A3["needs_review spike > 20% -> Inspect department_corrections"]
    end

    subgraph Maint["Scheduled Maintenance"]
        M1["Monthly: SELECT create_events_partition(next_month)"]
        M2["Weekly (Phase 12): ml/retrain.py (opted-in orgs only)"]
        M3["DB Backup: Automated pg_dump + restore drill"]
        M4["Key Rotation: Rotate JWT_SECRET & mailbox key_version"]
    end

    MailHealth --> A1
    DLQ --> A2
    Views --> A3
    A3 --> M2
```

---

## PART 6: SUMMARY

### 25. Requirements Traceability Matrix

| FR ID | Use Case | Primary Diagram(s) | Implementing Module / DB Artifact | Status |
| :--- | :--- | :--- | :--- | :--- |
| FR-1 | UC-01 | 9A, 10A, 13 | `backend/app/main.py`, `signup_workspace()`, `seed_org_defaults()` | Done |
| FR-2 | UC-02, UC-03 | 9A, 10A, 11C | `backend/app/main.py`, `verify_email()`, `resend_verification_token()` | Done |
| FR-3 | UC-04 | 9B, 10B, 11C, 20 | `backend/app/login.py`, `auth.py`, `_EmailLockCache`, `record_login()` | Done |
| FR-4 | UC-05 | 10B, 11C, 20 | `backend/app/login.py`, `deps.py` (`token_version`) | Done |
| FR-5 | UC-06 | 10C, 9D | `backend/app/manager.py`, `create_employee()`, `route_unassigned()` | Done |
| FR-6 | All | 13, 20 | `backend/db/schema_mt.sql` (5-layer RLS), `backend/app/db.py` | Done |
| FR-7 | UC-19 | 9C, 12C, 18 | `ml/prepare_data.py`, `ml/train.py`, `ml/predict.py`, `ml/__init__.py` | Done |
| FR-8 | UC-18 | 8, 10D, 14 | `worker/cleaner.py`, `tests/test_cleaner.py` | Planned (Ph 3) |
| FR-9 | UC-08, UC-17 | 8, 10D, 11E | `mailboxes`, `claim_mailbox()`, `release_mailbox()`, `worker/imap_worker.py` | DB Ready |
| FR-10 | UC-16, UC-17 | 8, 10D, 17B | `ticket_messages`, `lock_message()`, `ingest_email()`, `worker/pipeline.py` | DB Ready |
| FR-11 | UC-20 | 7, 17B | `priority_rules`, `departments`, `get_priority()`, `tests/test_priority.py` | DB Ready |
| FR-12 | UC-21 | 8, 9D, 11A | `pick_employee()`, `route_ticket()`, `assign_ticket()`, `lock_dept()` | DB Ready |
| FR-13 | UC-07, UC-10 | 9D, 10E, 11A | `assign_ticket()` (`TK001`), `deactivate_user()`, `routers/manager.py` | DB Ready |
| FR-14 | UC-12, UC-13, UC-14, UC-15 | 10F, 11A, 11D | `set_ticket_status()`, `transfer_department()`, `routers/tickets.py`, `me.py` | DB Ready |
| FR-15 | UC-09 | 10E, 14, 16 | 6 `security_invoker` views + `frontend/src/pages/` | Views Ready |
| FR-16 | UC-08 | 7, 19 | `departments.is_active`, `POST/PATCH /manager/departments` | Planned (Ph 8+) |
| FR-17 | UC-11, UC-22 | 8, 10E, 11B | `incidents`, `find_similar_recent()`, `detect_outage()`, `resolve_incident()` | DB Ready |
| FR-18 | UC-19 | 14, 16 | `ALTER TABLE departments` (`description`, `embedding`), `MiniLM ONNX INT8` | Planned (Ph 10) |
| FR-19 | UC-23 | 8, 10D, 24 | `ingestion_failures` (DLQ) | DB Ready |
| FR-20 | UC-24 | 9C, 18, 24 | `department_corrections`, `model_versions`, `ml/retrain.py` | Planned (Ph 12) |

---

### 26. Repository / Folder Structure

```text
Q-RES/
├── .env                          (gitignored local secrets)
├── .env.example                  (env template: APP_ENV, DB URLs, JWT_SECRET, pool)
├── .gitignore                    (ignores .env, .venv, *.pkl, raw.csv, node_modules)
├── README.md                     (roadmap + Phase 1 & Phase 2 Mermaid + benchmarks)
├── backend/
│   ├── db/
│   │   ├── schema_mt.sql         (14 base tables / 17 partitions, 6 views, RLS, functions)
│   │   └── smoke_test_mt.sql     (isolation & constraint verification SQL)
│   └── app/
│       ├── db.py                 (engine pool 10+10, timeouts, retry, SQLSTATE map)
│       ├── auth.py               (bcrypt 72B safe, timing guard, JWT + tv)
│       ├── deps.py               (JWT + tv check, SET LOCAL org_id, role guards)
│       ├── main.py               (fail-closed APP_ENV, /health, signup/verify/resend)
│       ├── login.py              (LRU lock cache, 256 semaphores, login/change-pw)
│       ├── manager.py            (POST /manager/employees + route_unassigned)
│       └── routers/              [Planned Phase 8: manager.py, tickets.py, me.py]
├── ml/
│   ├── __init__.py               (package exports: predict, predict_with_review)
│   ├── prepare_data.py           (Bitext + synthetic merge, dedupe, 70/15/15 split)
│   ├── train.py                  (SAFE_STOP_WORDS, alpha=1/C, tuning, 1-time eval)
│   ├── predict.py                (lru_cache, threshold=0.40, active-dept & .nnz guards)
│   ├── data/
│   │   ├── raw.csv               (gitignored Bitext 26,872 rows)
│   │   ├── synthetic.csv         (1,200 audited rows)
│   │   ├── clean.csv             (2,250 balanced rows)
│   │   ├── train.csv             (1,575 rows)
│   │   ├── val.csv               (337 rows)
│   │   └── test.csv              (338 rows — LOCKED)
│   ├── artifacts/
│   │   └── model.pkl             (gitignored, 83.1 KB)
│   ├── reports/
│   │   ├── metrics.json          (0.8965 Macro-F1, 0.205ms, threshold=0.40)
│   │   └── confusion_matrix.png  (test.csv confusion matrix plot)
│   ├── notebooks/                (empty; ready for optional EDA)
│   └── retrain.py                [Planned Phase 12]
├── worker/                       [Planned Phases 3-7, 10: cleaner, imap_worker, pipeline, outage, main]
├── frontend/                     [Planned Phase 9: React + Vite + Tailwind + Recharts]
├── tests/                        [Planned Phases 3-13: pytest suite + Locust]
└── docker-compose.yml            [Planned Phase 13]
```

---

### 27. Phase-Wise Implementation Roadmap with Milestones

| Phase | Milestone | Status | Key Gate / Deliverable |
| :--- | :--- | :--- | :--- |
| **Phase 0** | Environment Setup | **DONE** | `.venv`, Docker `pgvector/pgvector:pg16`, `.env`, `.gitignore` |
| **Phase 1** | Multi-Tenant DB + Hardened Auth | **DONE** | 17 tbls/parts, 5-layer `FORCE RLS`, LRU login shield, `tv+1` revoke, `POST /manager/employees` |
| **Phase 2** | Data + Baseline NLP Classifier | **DONE** | Leak-free split (`2,250`), `model.pkl` (`83.1 KB`, **`0.8965` F1**, **`0.205 ms`**), `ml/predict.py` |
| **Phase 3** | Text Cleaner | **Next** | `worker/cleaner.py` + 5 passing `pytest` cases in `tests/test_cleaner.py` |
| **Phase 4** | IMAP Email Worker | Planned | Dedicated Gmail App Password + 30s `APScheduler` poller + `claim_mailbox()` + dedup |
| **Phase 5** | Priority Rules Engine | Planned | Wire `get_priority()` + 10 `pytest` cases (`hacked -> P0`, `button color -> P3`) |
| **Phase 6** | Routing Engine | Planned | Load-balance test: 3 employees, 30 concurrent tickets -> ~10 each, 0 deadlocks |
| **Phase 7** | Atomic E2E Backend Pipeline | Planned | `process_mail()` -> `ingest_email()` -> mark IMAP `SEEN` strictly post-commit |
| **Phase 8** | Manager + Employee REST APIs | Planned | Full Swagger E2E: Login -> View -> Reassign (`TK001`) -> Solve -> Transfer |
| **Phase 9** | React + Vite Dashboards | Planned | Manager (KPIs, Recharts load bar, orange alerts) + Employee Queue (5s polling) |
| **Phase 10** | Outage Detection + Custom Depts | Planned | `MiniLM ONNX INT8 (~23 MB)` + `pgvector` (`cos > 0.80`, `>=10` in 10m) + dynamic dept descriptions |
| **Phase 11** | DistilBERT GPU Comparison | Planned | Colab T4 fine-tune vs `0.8965` F1 / `0.205 ms` baseline table |
| **Phase 12** | Feedback & Gated Retraining | Planned | `ml/retrain.py` reads opted-in `department_corrections`; swaps only if `test Macro-F1` improves |
| **Phase 13** | Load Test + Docker + CI/CD | Planned | Locust `100 tickets/min`, `docker-compose.yml`, GitHub Actions CI, live Beta deploy |

---

## Final Verification Checklist (All 27 Sections)

- [x] 1. Problem statement, goals, and scope (in scope vs out of scope)
- [x] 2. Stakeholders and actors with their roles
- [x] 3. Functional requirements (FR-1 through FR-20)
- [x] 4. Non-functional requirements (performance, security, scalability, reliability, usability, privacy, footprint)
- [x] 5. Constraints, dependencies, and assumptions (A-1 through A-8)
- [x] 6. Risks and mitigations
- [x] 7. Use Case Diagram (all 7 actors, `<<include>>`/`<<extend>>` relations)
- [x] 8. Activity Diagram (main end-to-end workflow with decisions, loops, and error paths + 8B real `orbitdesk.com` email walkthrough)
- [x] 9. Activity Diagrams for major sub-processes (9A Onboarding, 9B Login, 9C ML Training/Gating, 9D Routing/Deactivation)
- [x] 10. Sequence Diagrams (10A–10F; every actor from UC Diagram represented + failure/retry paths)
- [x] 11. State Machine Diagrams (11A Ticket, 11B Incident, 11C User/Session, 11D Availability, 11E Mailbox Lease)
- [x] 12. Class Diagrams (12A–12C; all 14 ER base tables mapped 1:1 + runtime service classes)
- [x] 13. ER Diagram (all 14 logical base tables / 17 physical partitions, PK/FK/UK, cardinalities)
- [x] 14. Component Diagram
- [x] 15. Package Diagram
- [x] 16. Deployment Diagram
- [x] 17. Data Flow Diagrams (Level 0 context & Level 1)
- [x] 18. Data / ML Pipeline Diagram
- [x] 19. API Design Table (implemented + planned endpoints)
- [x] 20. Authentication & Authorization Flow (5-layer RLS)
- [x] 21. Error handling and edge-case table
- [x] 22. Testing plan (unit, integration, E2E, load, ML metrics)
- [x] 23. CI/CD and release workflow diagram
- [x] 24. Monitoring, logging, and maintenance flow
- [x] 25. Traceability matrix (FR-1 through FR-20)
- [x] 26. Folder / repo structure
- [x] 27. Phase-wise implementation roadmap with milestones
