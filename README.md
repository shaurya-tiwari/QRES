# Qres - Quick Response & Smart Email Triage

> **One-line pitch:** Customer complaint emails are read, cleaned, classified by department and priority, routed to the least-loaded employee, and tracked live on manager & employee dashboards.

---

## Tech Stack & Learning Map (Learn Phase-by-Phase)

| Phase | Tech / Concept to Learn | Why We Use It |
| :--- | :--- | :--- |
| **Phase 0 ✅** | `venv`, `Docker + pgvector`, `.env` | Isolate packages, run Postgres + AI vectors cleanly, hide secrets |
| **Phase 1 ✅** | `PostgreSQL RLS`, `passlib/bcrypt`, `PyJWT`, `APIRouter` | Multi-tenant org isolation, safe auth, role guards & onboarding |
| **Phase 2 ✅** | `Stratified Split`, `TF-IDF + LogReg`, `Macro-F1` | Leak-free split, 0.21ms / 83 KB baseline NLP (0.8965 F1) |
| **Phase 3** | `BeautifulSoup`, `Regex`, `pytest` | Strip noisy HTML, mask PII (`<EMAIL>`/`<PHONE>`), unit test |
| **Phase 4** | `IMAP`, `Gmail App Passwords`, `APScheduler` | Poll unread inbox every 30s safely without crashing |
| **Phase 5** | `Hybrid Rules + Defaults` | Guarantee P0 urgency for fraud/hacked keywords |
| **Phase 6** | `Least-Load Balancing`, `pg_advisory_xact_lock` | Prevent race conditions when 2 mails route at once |
| **Phase 7** | `Atomic DB Transactions` | Save all tables + mark SEEN together so no mail is lost |
| **Phase 8** | `REST APIs`, `FastAPI Swagger (/docs)` | Clean role-protected endpoints for dashboards |
| **Phase 9** | `React + Vite + Tailwind`, `5s Polling`, `Recharts` | Fast UI, live ops refresh, agent workload bar charts |
| **Phase 10** | `Embeddings (MiniLM ONNX INT8)`, `Cosine Similarity`, `pgvector` | Outage grouping (`cos > 0.80`, `>=10` in 10m) + zero-retrain custom depts (~23 MB, no PyTorch) |
| **Phase 11** | `DistilBERT Fine-tuning`, `Accuracy vs. Latency` | Compare transformer F1 vs fast TF-IDF before prod choice |
| **Phase 12** | `Human-in-the-Loop Feedback`, `Gated Retraining` | Swap `model.pkl` only if held-out `test.csv` F1 improves |
| **Phase 13** | `Locust Load Test`, `Docker Compose`, `GitHub Actions CI` | Verify 100 tickets/min, 1-command startup, auto-tests on push |

---

## 1. Problem vs. Qres Solution

```text
┌────────────────────────────────────────────────────────┐
│ BEFORE (Manual Support)                                │
├────────────────────────────────────────────────────────┤
│ - Mixed complaints dumped into one shared inbox        │
│ - Manual sorting and slow ticket assignment            │
│ - Uneven workload across support agents                │
│ - Work gets stuck on offline employees                 │
│ - Flood of duplicate outage emails                     │
└────────────────────────────────────────────────────────┘
                            │
                            v
┌────────────────────────────────────────────────────────┐
│ AFTER (Qres Automated Triage)                          │
├────────────────────────────────────────────────────────┤
│ - Auto-ingested via IMAP every 30 seconds              │
│ - Auto Department (NLP) + Priority (P0 to P3)          │
│ - Least-load routing with DB concurrency lock          │
│ - Orange dashboard alerts + 1-click Reassign           │
│ - Auto Outage Incident grouping via pgvector           │
└────────────────────────────────────────────────────────┘
```

---

## 2. System Architecture (End-to-End Pipeline)

```mermaid
flowchart TD
    G["Gmail Inbox (UNSEEN)"] --> W["Email Worker (imap-tools + APScheduler)"]
    W --> D1{"Duplicate message_id?"}
    D1 -- "Yes" --> SKIP["Skip"]
    D1 -- "No" --> C["Text Cleaner (BeautifulSoup + talon + regex)"]
    C --> M["NLP Classifier (TF-IDF+LogReg / DistilBERT)"]
    M --> P["Priority Engine (Rules + Dept Defaults P0-P3)"]
    P --> D2{"24h Repeat Sender?"}
    D2 -- "Yes" --> APPEND["Append to Open Ticket"]
    D2 -- "No" --> O{"Outage Check (cosine > 0.80, >=10 in 10m)?"}
    O -- "Yes" --> INC["Group into 1 Incident (Senior Agent)"]
    O -- "No" --> R["Routing Engine (Least Load + Advisory Lock)"]
    APPEND --> DB[("PostgreSQL + pgvector")]
    INC --> DB
    R --> DB
    DB --> API["FastAPI Backend (JWT Auth)"]
    API --> MD["Manager Dashboard (React + Recharts)"]
    API --> ED["Employee Dashboard (React Queue)"]
```

```text
┌────────────────────────────────────────────────────────┐
│ 1. Gmail Inbox (UNSEEN mails)                          │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ 2. Email Worker (imap-tools + APScheduler, every 30s)  │
│    - Skip if message_id already exists in DB           │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ 3. Text Cleaner (BeautifulSoup + talon + regex)        │
│    - Strip HTML, signatures, mask EMAIL / PHONE / URL  │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ 4. NLP Department Model (TF-IDF+LogReg / DistilBERT)   │
│    - Predict 5 Depts + confidence (flag < 0.5 review)  │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ 5. Priority Engine (Keywords + Dept Defaults: P0-P3)   │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ 6. Repeat & Outage Checks (pgvector + MiniLM)          │
│    - Same sender in 24h? -> Append to open ticket      │
│    - >=10 similar in 10m (cos > 0.80)? -> 1 Incident   │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ 7. Routing Engine (Least Load + pg_advisory_xact_lock) │
│    - Tie-breaker: oldest last_assigned_at              │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ 8. PostgreSQL + pgvector DB  ──>  FastAPI (JWT Auth)   │
└───────────────────────────┬────────────────────────────┘
                            │
             ┌──────────────┴──────────────┐
             v                             v
┌─────────────────────────┐   ┌──────────────────────────┐
│ Manager Dashboard       │   │ Employee Dashboard       │
│ (Cards, Grid, Feed)     │   │ (Queue, Status, Flag)    │
└─────────────────────────┘   └──────────────────────────┘
```

---

## 3. Daily Execution Rule

```text
┌────────────────────────────────────────────────────────┐
│ 1. Morning: Pick 1 task from the active phase          │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ 2. Build: Write clean, focused code for that task      │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ 3. Test: Verify the task works before committing       │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ 4. Commit: git commit -m "phaseX: <task>"              │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ 5. Night Log (2 lines):                                │
│    - Today: what got finished                          │
│    - Tomorrow: exact next task                         │
└────────────────────────────────────────────────────────┘
```

> **Golden Rule:** Never move to the next phase until the current phase's **DONE WHEN** gate passes.

---

## 4. Phase-Wise Guided Roadmap (Phase 0 to Phase 13)

### Big-Picture Order (MVP Core vs. Phase 2)

```text
┌────────────────────────────────────────────────────────┐
│ MVP CORE (Build First: Phases 0 -> 9, then 13)         │
├────────────────────────────────────────────────────────┤
│  Phase 0 (Setup)       ──> Phase 1 (DB + Login)        │
│  Phase 2 (ML Baseline) ──> Phase 3 (Text Cleaner)      │
│  Phase 4 (Mail Worker) ──> Phase 5 (Priority Rules)    │
│  Phase 6 (Routing)     ──> Phase 7 (Full Pipeline)     │
│  Phase 8 (APIs)        ──> Phase 9 (React Dashboards)  │
│  Phase 13 (Tests + Docker + CI/CD + Deploy + Demo)     │
└────────────────────────────────────────────────────────┘
                            │
                            v
┌────────────────────────────────────────────────────────┐
│ PHASE 2 ADD-ONS (After MVP Works: Phases 10 -> 12)     │
├────────────────────────────────────────────────────────┤
│  Phase 10 (24h Repeat + pgvector Outage Grouping)      │
│  Phase 11 (DistilBERT Comparison on Colab)             │
│  Phase 12 (Feedback Table + Weekly Retrain Script)     │
└────────────────────────────────────────────────────────┘
```

---

### Phase 0: Setup (Day 1) `[MVP - COMPLETED ✅]`

> **Learn First (Tech & Why):** `venv` (isolate project packages), `Docker + pgvector` (run Postgres + AI vector search cleanly without polluting Mac), `.env` (keep secrets out of Git).  
> **Guide:** Let's start from zero—set up the repo, Python environment, Postgres container, and `.env` secrets before writing any app code.  
> **Where:** Terminal in project root `Q-RES/` + GitHub + Docker Desktop.

```text
┌────────────────────────────────────────────────────────┐
│ First, create GitHub repo & local folders:             │
│  - Where: Q-RES/ root in terminal + GitHub             │
│  - Folders: backend/ worker/ ml/ frontend/ tests/      │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, create Python venv & install packages:           │
│  - Where: Q-RES/.venv via pip                          │
│  - fastapi uvicorn sqlalchemy alembic psycopg2 pytest  │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Now start Postgres with pgvector:                      │
│  - Where: Docker Desktop / `docker run` in terminal    │
│  - Image: pgvector/pgvector                            │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Finally, save secrets & ignore them:                   │
│  - Where: Q-RES/.env (DB_URL, JWT_SECRET)              │
│  - Add .env and .venv/ to Q-RES/.gitignore             │
└───────────────────────────┬────────────────────────────┘
                            v
╔════════════════════════════════════════════════════════╗
║ DONE WHEN: `docker ps` shows Postgres running and      ║
║ Python connects to it cleanly.                         ║
╚════════════════════════════════════════════════════════╝
```

---

### Phase 1: Multi-Tenant Database + Auth + Login (Days 2-3) `[MVP - COMPLETED ✅]`

> **Learn First (Tech & Why):** `PostgreSQL Multi-Tenant + RLS` (keep every company's data isolated), `passlib/bcrypt` (hash passwords safely), `PyJWT` (stateless role & org tokens), `FastAPI APIRouter` (clean modular routes).  
> **Guide:** Postgres is running! Set up the multi-tenant schema, company signup, email verify, shared login, and admin employee creation.  
> **Where:** `backend/db/` (`schema_mt.sql`, `smoke_test_mt.sql`) and `backend/app/` (`db.py`, `auth.py`, `deps.py`, `main.py`, `login.py`, `manager.py`), tested at `http://127.0.0.1:8000/docs`.

#### Phase 1 System Design Flow (Admin `vikram@orbitdesk.com` + Employee `meera@orbitdesk.com`)

```mermaid
flowchart TD
    A["1. Admin Sign Up: vikram@orbitdesk.com (POST /auth/signup-workspace)"] --> V["Pydantic Trim + NormalizedEmailStr + 72B Bcrypt"]
    V --> DB1[("Postgres signup_workspace(): Org + 5 Depts + 8 Rules + Admin tv=1")]
    DB1 --> R{"Token Lost or Expired?"}
    R -- "Yes" --> RV["POST /auth/resend-verification (60s Cooldown, Anti-Enum 200)"]
    RV --> VF["2. Verify Email: POST /auth/verify-email (SHA-256 Token)"]
    R -- "No" --> VF

    VF --> L["3. Shared Login: POST /auth/login (vikram@orbitdesk.com or meera@orbitdesk.com)"]
    L --> CG["Burst Shield: OrderedDict LRU 429 Cache + Semaphore(5) + Timing Guard + Pool Release"]
    CG --> RL["Postgres record_login(): 0 Locks on Valid | Lock at 5 Fails"]
    RL --> JWT["Issues Multi-Tenant JWT (sub, org_id, role, tv)"]

    JWT --> DEP["4. API Guard (deps.py): Verify JWT + Match tv + SET LOCAL org_id (RLS)"]
    DEP --> MCP{"must_change_password = True?"}
    MCP -- "Yes (meera first login)" --> CP["403 Blocked -> POST /auth/change-password (tv+1, Old JWT 401, New JWT)"]
    CP --> DEP
    MCP -- "No" --> ROLE{"User Role?"}

    ROLE -- "admin (vikram@orbitdesk.com)" --> ADM["Manager Access: POST /manager/employees (Adds meera@orbitdesk.com)"]
    ADM --> DB2[("Postgres FORCE RLS + lock_dept(): Isolates Org & Routes Waiting Tickets")]
    ADM -. "Creates Employee (must_change_password=True)" .-> L

    ROLE -- "employee (meera@orbitdesk.com)" --> EMP["Employee Access Only (403 Blocked on /manager/*)"]
```

```text
┌────────────────────────────────────────────────────────┐
│ First, run schema_mt.sql + smoke_test_mt.sql:          │
│  - 17 tables/partitions, RLS locks & DB functions      │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, set up db.py, auth.py & deps.py:                 │
│  - Tunable pool (10+10, 57014->504), JWT+tv, RLS guard │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Now build main.py (signup + verify + resend):          │
│  - Creates org + 5 depts + 8 rules + anti-enum resend  │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, add login.py (login + change-password):          │
│  - LRU lock cache, shared attempt helper, tv+1 revoke  │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Finally, add manager.py (POST /manager/employees):     │
│  - Pool release before bcrypt, RLS re-bind, auto-route │
└───────────────────────────┬────────────────────────────┘
                            v
╔════════════════════════════════════════════════════════╗
║ DONE ✅ (COMPLETE & POLISHED): E2E Admin -> Employee,  ║
║ 25 concurrent logins, brute-force 429, LRU lock cache, ║
║ resend cooldown, tv+1 revoke & FORCE RLS all verified. ║
╚════════════════════════════════════════════════════════╝
```

---

### Phase 2: Data + Baseline Model (Days 4-6) `[MVP - COMPLETED ✅]`

> **Learn First (Tech & Why):** `Stratified Split` (prevent test leakage), `TF-IDF + LogisticRegression` (fast 0.21ms NLP baseline), `Macro-F1 & Confusion Matrix` (fair scoring across all 5 departments), `SAFE_STOP_WORDS` (remove `"the/on/our"` bias while keeping `"not/no/never"`).  
> **Guide:** Auth & DB are ready! Collect & audit data, clean & balance, lock test set, train & tune baseline classifier, verify on tricky emails, and ship `ml/predict.py`.  
> **Where:** `ml/data/` (`raw.csv`, `synthetic.csv`, `clean.csv`, `train.csv`, `val.csv`, `test.csv`), `ml/prepare_data.py`, `ml/train.py`, `ml/artifacts/model.pkl`, `ml/reports/` (`metrics.json`, `confusion_matrix.png`), `ml/__init__.py`, `ml/predict.py`.

#### Phase 2 System Design Flow (Connected to Phase 1 `orbitdesk.com`: `vikram@orbitdesk.com` + `meera@orbitdesk.com`)

```mermaid
flowchart TD
    S1["1A. Bitext raw.csv (26,872 rows, .gitignore)"] --> P1["ml/prepare_data.py: Filter 18 clean intents (drop complaint/newsletter/contact_*)"]
    S2["1B. AI synthetic.csv (1,200 rows: UI 450, Backend 450, Pay/Del/Acc 100 each)"] --> P2["Validate schema, blanks & exact dept names (0 dupes, 0 dept-word leaks)"]

    P1 --> C1["clean_complaint_text(): Strip {{...}} & #12345 IDs (keep 500/502/503/504/2FA)"]
    C1 --> RR["load_bitext_topup(): Round-robin 350 rows each for Payment, Delivery, Account"]
    P2 --> MG["pd.concat() Merge -> 2,250 rows"]
    RR --> MG

    MG --> DD["remove_duplicates_and_conflicts(): normalize_key() drops dupes & cross-dept conflicts"]
    DD --> CL[("ml/data/clean.csv (2,250 rows = exact 450/dept)")]
    CL --> SP["split_and_verify(): Stratified 70/15/15 + assert isdisjoint() (0 leakage)"]

    SP --> TR[("train.csv (1,575 rows)")]
    SP --> VA[("val.csv (337 rows)")]
    SP --> TE[("test.csv (338 rows - LOCKED)")]

    TR --> TN["ml/train.py: SAFE_STOP_WORDS (drop the/on/our, keep not/no/never/still/after)"]
    TN --> PL["Pipeline: TfidfVectorizer(sublinear_tf, min_df=2, max=10000) + LogReg(alpha=1/C, balanced)"]
    PL --> GD["pick_best_config(): Grid ngram (1,1)/(1,2) x C (0.5..5.0) | Check train-val gap"]
    VA --> GD

    GD --> WN["Winner: ngram=(1,1), C=1.0 (alpha=1.00) | train=0.9765, val=0.8856, gap=+0.0909"]
    WN --> INS["show_top_words() + inspect_validation() + pick_review_threshold() -> 0.40"]
    INS --> ST["stress_test_samples(): 8 tricky mixed emails (7/8 AUTO + 1 REVIEW)"]

    WN --> RF["Refit Winner on train+val (1,912 rows)"]
    ST --> RF
    RF --> EV["save_final_artifacts(): 1-Time Run on Locked test.csv (338 rows)"]
    TE --> EV

    EV --> M1[("ml/artifacts/model.pkl (83.1 KB, .gitignore)")]
    EV --> M2[("ml/reports/metrics.json (Acc 0.8964 | Macro-F1 0.8965 | 0.21ms)")]
    EV --> M3[("ml/reports/confusion_matrix.png (UI 0.88, BE 0.91, Pay 0.91, Del 0.87, Acc 0.91)")]

    EM["Incoming Complaint Email to orbitdesk.com"] --> CLN["Phase 3 (Next): worker/cleaner.py (HTML/sig/PII)"]
    CLN --> PR["ml/__init__.py + ml/predict.py: lru_cache(model.pkl) + threshold=0.40"]
    M1 --> PR
    M2 --> PR
    ORG[("Postgres FORCE RLS: orbitdesk.com active departments (is_active=TRUE)")] --> PR

    PR --> FL["Multi-Tenant Filter (allowed_departments) + Safety Guards"]
    FL --> CHK{"conf < 0.40 OR known_tokens < 2 (.nnz) OR inactive top dept?"}
    CHK -- "Yes" --> RV["needs_review=True -> Best active desk + Review Badge for vikram@orbitdesk.com"]
    CHK -- "No" --> AR["needs_review=False -> Auto-Route (Phase 6/7) to meera@orbitdesk.com"]
```

```text
┌────────────────────────────────────────────────────────┐
│ First, setup env & folders (Python 3.15.2 arm64):      │
│  - numpy 2.5.5, pandas 3.1.2, sklearn 1.10.0, joblib   │
│  - ml/{artifacts,data,notebooks,reports} created       │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, collect & audit raw.csv + synthetic.csv:         │
│  - Bitext raw.csv (26,872 rows) + AI 1,200 rows        │
│  - Verified 0 nulls, 0 dupes, 0 dept-word leaks        │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Now run ml/prepare_data.py (clean + balance + split):  │
│  - Strip {{...}} & #ID (keep 500/503/2FA), round-robin │
│  - clean.csv (2,250), train (1,575), val (337), test   │
│    (338 LOCKED), zero-leakage assert PASSED            │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, run ml/train.py (SAFE_STOP_WORDS + alpha=1/C):   │
│  - Tuned ngram=(1,1), C=1.0, zero FutureWarnings       │
│  - Fixed the/on/our bias; kept not/no/never/still      │
│  - Saved model.pkl (83.1 KB), metrics.json & PNG chart │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Finally, add ml/__init__.py + ml/predict.py:           │
│  - lru_cache load, threshold=0.40, allowed_departments │
│  - .nnz < 2 & inactive-dept safety guards verified     │
└───────────────────────────┬────────────────────────────┘
                            v
╔════════════════════════════════════════════════════════╗
║ DONE ✅ (COMPLETE): test Macro-F1 = 0.8965 (89.7%),    ║
║ Acc = 0.8964, Avg Latency = 0.21 ms, Size = 83.1 KB,   ║
║ Delivery/help/shop/hacked live tests all PASSED.       ║
╚════════════════════════════════════════════════════════╝
```

#### Phase 2 Baseline Benchmark Results (`ml/reports/metrics.json`)

> Future models (`DistilBERT` / `MiniLM` / retrained `model.pkl` in Phases 11–12) are only promoted if they beat this held-out `test.csv` score.

| Metric | Value | Notes |
| :--- | :--- | :--- |
| **Model** | `TfidfVectorizer + LogisticRegression` | `ngram_range=(1, 1)`, `C=1.0` (`alpha=1.0`), `SAFE_STOP_WORDS` |
| **Dataset Split** | `1,575` train / `337` val / `338` test | `2,250` clean rows (exact `450` per dept, `0` leakage) |
| **Final Fit** | `train + val` (`1,912` rows) | Locked config evaluated **once** on `test.csv` |
| **Val Macro-F1** | **`0.8856`** (`88.6%`) | `train=0.9765`, `gap=+0.0909` (no overfitting) |
| **Test Accuracy** | **`0.8964`** (`89.6%`) | Unseen held-out `test.csv` (`338` emails) |
| **Test Macro-F1** | **`0.8965`** (`89.7%`) | Primary benchmark (fair average across 5 depts) |
| **Review Threshold** | **`0.40`** | `14.2%` flagged on val; `95.8%` accuracy on auto-routed mails |
| **Avg Latency** | **`0.205 ms / email`** | CPU-only (`~4,800` emails/sec, 50× faster than `<10ms` target) |
| **Model Size** | **`83.1 KB`** | `ml/artifacts/model.pkl` (Render Free `512 MB` friendly) |

**Per-Department F1 Breakdown (`test.csv`):**

| Department | F1 Score | Support (`test.csv`) |
| :--- | :--- | :--- |
| **`Backend`** | **`0.9143`** (`91.4%`) | `67` |
| **`Payment`** | **`0.9091`** (`90.9%`) | `68` |
| **`Account`** | **`0.9091`** (`90.9%`) | `68` |
| **`UI`** | **`0.8759`** (`87.6%`) | `67` |
| **`Delivery`** | **`0.8741`** (`87.4%`) | `68` |

![Qres Baseline Confusion Matrix](ml/reports/confusion_matrix.png)

*(Raw proof: [metrics.json](ml/reports/metrics.json) & [confusion_matrix.png](ml/reports/confusion_matrix.png))*

---

### Phase 3: Text Cleaner (Day 7) `[MVP]`

> **Learn First (Tech & Why):** `BeautifulSoup` (strip HTML tags), `Regex` (mask PII like emails/phones/URLs so the model learns intent, not personal data), `pytest` (automated unit tests).  
> **Guide:** Our model works on clean text, but real emails are noisy HTML! Let's build a cleaner before connecting Gmail.  
> **Where:** Write cleaner in `worker/cleaner.py` and unit tests in `tests/test_cleaner.py` (run `pytest` in terminal).

```text
┌────────────────────────────────────────────────────────┐
│ First, create clean_text(raw) entry function:          │
│  - Where: worker/cleaner.py                            │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, strip HTML tags using BeautifulSoup              │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Now strip quoted replies & email signatures:           │
│  - Use talon or clean regex patterns                   │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, mask entities: <EMAIL>, <PHONE>, <URL>           │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Now normalize & combine fields:                        │
│  - Lowercase, collapse spaces (keep numbers!)          │
│  - Join Subject + Body                                 │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Finally, write 5 pytest cases & run pytest:            │
│  - Where: tests/test_cleaner.py                        │
│  - Cover HTML mail, reply chain, phone mail, etc.      │
└───────────────────────────┬────────────────────────────┘
                            v
╔════════════════════════════════════════════════════════╗
║ DONE WHEN: Messy HTML email yields clean text and all  ║
║ 5 pytest tests pass.                                   ║
╚════════════════════════════════════════════════════════╝
```

---

### Phase 4: Email Worker (Days 8-9) `[MVP]`

> **Learn First (Tech & Why):** `IMAP Protocol` (fetch unread inbox emails), `Gmail App Passwords` (safe login with 2FA), `APScheduler` (run background polling every 30s without crashing).  
> **Guide:** Text cleaner is tested! Now let's set up a dedicated Gmail inbox and build a worker that polls every 30s without crashing.  
> **Where:** Google Account (`myaccount.google.com` -> App Passwords), credentials in `.env`, polling code in `worker/imap_worker.py`.

```text
┌────────────────────────────────────────────────────────┐
│ First, create Gmail App Password:                      │
│  - Where: Separate Gmail -> myaccount.google.com       │
│  - Enable 2-Step Verification -> generate App Password │
│  - Save GMAIL_USER & GMAIL_APP_PASS in .env            │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, connect via IMAP (imap-tools) & fetch UNSEEN:    │
│  - Where: worker/imap_worker.py                        │
│  - Print message_id, from, subject, body               │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Now test live inbox: send 3 mails to that Gmail        │
│  - Confirm all 3 print in terminal                     │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, add DB duplicate guard:                          │
│  - Check message_id in Postgres `tickets` table; skip  │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Finally, schedule every 30s with APScheduler:          │
│  - Where: worker/main.py                               │
│  - Log errors cleanly; never crash the worker          │
└───────────────────────────┬────────────────────────────┘
                            v
╔════════════════════════════════════════════════════════╗
║ DONE WHEN: Email prints in terminal within 30s, and    ║
║ re-running never creates duplicate entries.            ║
╚════════════════════════════════════════════════════════╝
```

---

### Phase 5: Priority Rules (Day 10) `[MVP]`

> **Learn First (Tech & Why):** `Hybrid Rule + Default Priority` (guaranteed P0 for critical security/fraud keywords even when a department's default priority is lower).  
> **Guide:** Mails are flowing in! Now let's teach Qres how urgent each ticket is (P0 to P3) using keyword rules & department defaults.  
> **Where:** Tables in `backend/app/models.py`, seed in `backend/scripts/seed_rules.py`, logic in `backend/app/priority.py`, tests in `tests/test_priority.py`.

```text
┌────────────────────────────────────────────────────────┐
│ First, add priority_rules + department_defaults tbls:  │
│  - Where: backend/app/models.py + Alembic migration    │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, seed urgency keywords & dept defaults:           │
│  - Where: backend/scripts/seed_rules.py                │
│  - P0: fraud, hacked, unauth | P1: failed, refund      │
│  - Fallback priority default per department            │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Now write get_priority(text, dept):                    │
│  - Where: backend/app/priority.py                      │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Finally, write 10 pytest cases & run `pytest`:         │
│  - Where: tests/test_priority.py                       │
└───────────────────────────┬────────────────────────────┘
                            v
╔════════════════════════════════════════════════════════╗
║ DONE WHEN: "my account was hacked" -> P0 and           ║
║ "button color wrong" -> P3 (all 10 tests pass).        ║
╚════════════════════════════════════════════════════════╝
```

---

### Phase 6: Routing Engine (Days 11-12) `[MVP]`

> **Learn First (Tech & Why):** `Least-Load Balancing` + `pg_advisory_xact_lock` (Postgres transaction lock so 2 concurrent emails never pick the same employee at the exact same millisecond).  
> **Guide:** We know the department and priority—now let's assign each ticket fairly to the least-loaded employee without race conditions.  
> **Where:** Routing logic in `backend/app/routing.py` and balance tests in `tests/test_routing.py`.

```text
┌────────────────────────────────────────────────────────┐
│ First, write get_load(employee) & pick_employee(dept): │
│  - Where: backend/app/routing.py                       │
│  - Load = count of assigned + in_progress tickets      │
│  - Active in dept, min load, tie = oldest assigned_at  │
│  - No active employee in dept? -> status = unassigned  │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, wrap assignment in pg_advisory_xact_lock:        │
│  - Prevents 2 concurrent mails hitting same employee   │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Now log assignment & event history:                    │
│  - Insert rows into `assignments` & `ticket_events`    │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Finally, run load-balance test (3 emps, 30 fake tix):  │
│  - Where: tests/test_routing.py                        │
└───────────────────────────┬────────────────────────────┘
                            v
╔════════════════════════════════════════════════════════╗
║ DONE WHEN: After 30 tickets, each of the 3 employees   ║
║ has ~10 tickets assigned.                              ║
╚════════════════════════════════════════════════════════╝
```

---

### Phase 7: End-to-End Backend Pipeline (Days 13-14) `[MVP]`

> **Learn First (Tech & Why):** `Atomic DB Transactions` (save ticket + assignment + event together and mark Gmail SEEN only after commit—so crashes never lose or duplicate emails).  
> **Guide:** Every backend piece works on its own! Now let's wire them into one atomic `process_mail()` pipeline and test with real emails.  
> **Where:** Pipeline in `worker/pipeline.py` (calls `worker/cleaner.py`, `ml/predict.py`, `backend/app/priority.py`, `backend/app/routing.py`), wired into `worker/imap_worker.py`.

```text
┌────────────────────────────────────────────────────────┐
│ First, write process_mail(mail) in 1 DB transaction:   │
│  - Where: worker/pipeline.py                           │
│  - dup check -> clean -> predict -> priority ->        │
│    route -> DB save + needs_review from ml/predict.py  │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, call process_mail() inside worker/imap_worker.py │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Now mark Gmail mail SEEN ONLY after DB commit succeeds │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Finally, send 10 diverse real mails & check Postgres   │
└───────────────────────────┬────────────────────────────┘
                            v
╔════════════════════════════════════════════════════════╗
║ DONE WHEN: Send a mail -> within 1 min it appears in   ║
║ `tickets` with right dept, priority, and employee.     ║
╚════════════════════════════════════════════════════════╝
```

> **TODO (Phase 7 — Required Fix: Align `needs_review` Threshold in DB):**  
> - **Where:** [schema_mt.sql:L724](backend/db/schema_mt.sql#L724) and [L729](backend/db/schema_mt.sql#L729) inside `ingest_email()` currently hardcode `coalesce(p_confidence < 0.5, FALSE)` (both for `tickets.needs_review` and the `flagged_review` event), while tuned [metrics.json](ml/reports/metrics.json) uses **`0.40`**.  
> - **Action:** Pass `p_needs_review boolean DEFAULT NULL` directly from `ml/predict.py`'s `predict_with_review()` into `ingest_email()` (falling back to `p_confidence < 0.40` only if `NULL`).  
> - **Why Required:**  
>   1. **Stops alert fatigue:** On `val.csv`, `0.50` flags **`26.1%`** of emails vs **`14.2%`** at **`0.40`** (auto-routed accuracy stays **`95.8%`**).  
>   2. **Keeps `ml/predict.py` safety guards alive:** Without passing `p_needs_review`, Postgres ignores the `< 2` known-words guard (`.nnz < 2`) and the inactive-department conflict flag (`inactive_top_conflict`).  
>   3. **Single source of truth:** Future Phase 12 threshold updates in `metrics.json` will stay synced with both `tickets.needs_review` and `ticket_events` (`flagged_review`).  
> - *(Note: Assumption A-4 — adding `description` + `embedding vector(384)` to `departments` — is already tracked under Phase 10 below.)*

---

### Phase 8: Manager + Employee APIs (Days 15-16) `[MVP]`

> **Learn First (Tech & Why):** `REST APIs + Role Guards` (clean GET/POST/PATCH routes + FastAPI Swagger `/docs` to test full manager/employee workflows before UI).  
> **Guide:** The full backend pipeline works in the DB! Now let's expose FastAPI endpoints so dashboards can read, reassign, and solve tickets.  
> **Where:** Routers in `backend/app/routers/` (`manager.py`, `tickets.py`, `me.py`), tested in browser at `http://localhost:8000/docs`.

```text
┌────────────────────────────────────────────────────────┐
│ First, build Manager endpoints:                        │
│  - Where: backend/app/routers/manager.py               │
│  - GET  /manager/summary (total, done, pending, unatt) │
│  - GET  /manager/employees (name, state, done, load)   │
│  - GET  /manager/feed     (all / unattended / solved)  │
│  - POST /tickets/{id}/reassign                         │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, build Employee endpoints:                        │
│  - Where: backend/app/routers/tickets.py & me.py       │
│  - GET   /me/tickets                                   │
│  - PATCH /tickets/{id}/status (saves opened/solved_at) │
│  - PATCH /me/availability                              │
│  - POST  /tickets/{id}/transfer (+ feedback table row) │
└───────────────────────────┬────────────────────────────┘
                            v
╔════════════════════════════════════════════════════════╗
║ DONE WHEN: Full flow works in Swagger (/docs):         ║
║ Login -> View Ticket -> Reassign -> Employee Solves.   ║
╚════════════════════════════════════════════════════════╝
```

---

### Phase 9: Frontend Dashboards (Days 17-21) `[MVP]`

> **Learn First (Tech & Why):** `React + Vite + Tailwind` (fast component UI), `Polling (5s)` (live dashboard updates), `Recharts` (visualize agent workload bars).  
> **Guide:** Backend & APIs are solid! Now let's move to React—create the frontend environment and build the Manager and Employee dashboards.  
> **Where:** Create Vite app inside `frontend/`, UI pages in `frontend/src/pages/`, run locally at `http://localhost:5173`.

```text
┌────────────────────────────────────────────────────────┐
│ First, create the React environment:                   │
│  - Where: `frontend/` via `npm create vite@latest`     │
│  - Install Tailwind CSS + Recharts + Axios/Fetch       │
│  - Add 5-second auto-refresh polling                   │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, build Login & role routing:                      │
│  - Where: frontend/src/pages/Login.jsx                 │
│  - Save JWT token & redirect to /manager or /employee  │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Now build the Manager Dashboard:                       │
│  - Where: frontend/src/pages/ManagerDashboard.jsx      │
│  - Top summary cards + Employee load bar (Recharts)    │
│  - Employee grid (Green / Grey / Orange status logic)  │
│  - Master Feed + tabs (All / Unatt / Inc / Solved)     │
│  - Reassign popup + Add Employee form                  │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Finally, build the Employee Dashboard:                 │
│  - Where: frontend/src/pages/EmployeeDashboard.jsx     │
│  - Personal ticket queue + status update controls      │
│  - Online/Offline availability toggle                  │
│  - "Send to Other Department" feedback button          │
└───────────────────────────┬────────────────────────────┘
                            v
╔════════════════════════════════════════════════════════╗
║ DONE WHEN: Mail arrives -> shows on Manager Dashboard  ║
║ -> Reassign -> appears in Employee queue.              ║
╚════════════════════════════════════════════════════════╝
```

---

### Phase 10: Duplicate + Outage Detection (Days 22-24) `[Phase 2]`

> **Learn First (Tech & Why):** `Sentence Embeddings (all-MiniLM-L6-v2)` + `Cosine Similarity` + `pgvector` (turn text into vectors so we detect *meaning* similarity > 0.80 and group mass outages into 1 Incident).  
> **Guide:** MVP is live! Now let's stop repeat customer noise and detect mass outages automatically using embeddings + pgvector.  
> **Where:** Embedding + outage logic in `worker/outage.py`, `incidents` model in `backend/app/models.py`, banner in `frontend/`, spike test in `tests/test_outage.py`.

```text
┌────────────────────────────────────────────────────────┐
│ First, add 24h repeat customer check:                  │
│  - Where: worker/pipeline.py                           │
│  - Same sender + open ticket in 24h -> append message  │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, generate ticket embeddings (NO PyTorch needed!): │
│  - Where: worker/outage.py (MiniLM-L6-v2 ONNX INT8)    │
│  - ~23 MB model (fits free 512 MB tier, ~10-30ms CPU)  │
│  - Save 384-dim vector in `tickets.embedding` column   │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Bonus: Zero-retrain dynamic custom company depts:      │
│  - Add `description` + `embedding vector(384)` to      │
│    `departments` table (per-org, RLS isolated)         │
│  - Match email vector vs ONLY org's active depts       │
│    (fallback for unseen depts like Tailoring/Legal)    │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Now query pgvector for outage spikes:                  │
│  - Last 10m tickets with cosine similarity > 0.80      │
│  - Count >= 10 -> 1 `incidents` row, group tickets     │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, add red alert banner + bulk close on resolve:    │
│  - Where: backend/app/routers/ + ManagerDashboard.jsx  │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Finally, run spike test script (15 similar mails):     │
│  - Where: tests/test_outage.py                         │
└───────────────────────────┬────────────────────────────┘
                            v
╔════════════════════════════════════════════════════════╗
║ DONE WHEN: 15 similar mails create 1 Incident with NO  ║
║ individual employee assignments.                       ║
╚════════════════════════════════════════════════════════╝
```

---

### Phase 11: DistilBERT Comparison (Days 25-27) `[Phase 2]`

> **Learn First (Tech & Why):** `DistilBERT Fine-tuning (Transformers)` + `Accuracy vs. Latency Tradeoff` (compare transformer macro-F1 against fast TF-IDF `<10ms` inference before choosing production model).  
> **Guide:** Baseline TF-IDF is running—now let's fine-tune DistilBERT on GPU, measure latency vs accuracy, and pick the best model.  
> **Where:** Train on **Google Colab (free T4 GPU)** using `ml/data/{train,val,test}.csv`, save comparison table in `ml/reports/`.

```text
┌────────────────────────────────────────────────────────┐
│ First, open Google Colab (GPU runtime):                │
│  - Upload ml/data/train.csv, val.csv, test.csv         │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, fine-tune DistilBERT in Colab notebook:          │
│  - Use HuggingFace `transformers` (3 epochs)           │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Now evaluate BOTH models on the exact same test.csv:   │
│  - Record macro-F1 + avg latency over 1,000 calls      │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Finally, log 2-row table & wire winner into ml/:       │
│  Model           | Macro-F1 | Avg Latency              │
│  TF-IDF + LogReg |   ...    |   ... ms                 │
│  DistilBERT      |   ...    |   ... ms                 │
└───────────────────────────┬────────────────────────────┘
                            v
╔════════════════════════════════════════════════════════╗
║ DONE WHEN: 2-row comparison table is complete and the  ║
║ selected model is wired into ml/predict.py.            ║
╚════════════════════════════════════════════════════════╝
```

---

### Phase 12: Feedback + Retrain Loop (Day 28) `[Phase 2]`

> **Learn First (Tech & Why):** `Human-in-the-Loop Feedback` + `Gated Retraining` (learn from employee corrections, but replace `model.pkl` ONLY if held-out `test.csv` F1 actually improves).  
> **Guide:** Employees flag misclassified tickets—now let's automate weekly retraining so the model learns from real corrections safely.  
> **Where:** Retrain script at `ml/retrain.py` (reads Postgres `feedback` table, updates `ml/model.pkl`, logs metrics to `ml/metrics.csv` or MLflow).

```text
┌────────────────────────────────────────────────────────┐
│ First, pull corrected labels from Postgres `feedback`  │
│  - Where: ml/retrain.py                                │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, merge with ml/data/train.csv & retrain model     │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Now gate on ml/data/test.csv:                          │
│  - Replace ml/model.pkl ONLY if new macro-F1 improves  │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Finally, log metrics in MLflow or ml/metrics.csv       │
└────────────────────────────────────────────────────────┘
```

---

### Phase 13: Testing + Deploy + Docs (Days 29-33) `[MVP Finish]`

> **Learn First (Tech & Why):** `Locust Load Testing` (verify 100 tickets/min), `Docker Compose` (1-command 4-service startup), `GitHub Actions CI` (auto-run pytest on every push).  
> **Guide:** Feature work is done! Time to stress-test everything, containerize all 4 services, automate CI, deploy, and record the demo.  
> **Where:** `tests/`, `backend/Dockerfile`, `worker/Dockerfile`, `frontend/Dockerfile`, `docker-compose.yml`, `.github/workflows/`, Render / Railway.

```text
┌────────────────────────────────────────────────────────┐
│ First, run full pytest + scenario + Locust load tests: │
│  - Where: tests/ + tests/locustfile.py                 │
│  - Check 30-ticket balance & 100 tickets/min latency   │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Next, Dockerize all 4 services:                        │
│  - Dockerfiles in: backend/, worker/, frontend/        │
│  - Compose at: Q-RES/docker-compose.yml                │
│    (api, worker, postgres, frontend)                   │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Now set up CI/CD & cloud hosting:                      │
│  - CI: .github/workflows/ci.yml (pytest on push)       │
│  - Host: Render or Railway (set .env secrets in UI)    │
└───────────────────────────┬────────────────────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ Finally, polish README.md & record 2-min demo video:   │
│  - Arch diagram, screenshots, F1 table, setup steps    │
│  - Demo: send mail -> dashboard -> reassign -> solve   │
└───────────────────────────┬────────────────────────────┘
                            v
╔════════════════════════════════════════════════════════╗
║ DONE WHEN: Anyone can clone and run the whole stack    ║
║ with `docker compose up`.                              ║
╚════════════════════════════════════════════════════════╝
```

---

## 5. End-to-End Flow Example

### Normal Ticket (`10:30 AM`)

```text
[10:30:00] Rahul sends: "Order 4521 not delivered 3 days"
    │
    v
[10:30:20] Worker fetches UNSEEN (message_id="abc123")
           -> Not in DB
    │
    v
[Cleaner]  "order not delivered . my order 4521..."
    │
    v
[Model]    Dept = Delivery (0.94) -> Priority = P2
    │
    v
[Checks]   24h Repeat? No -> 10m Similar = 2 (<10) -> Normal
    │
    v
[Routing]  Rohit=0 (Offline), Neha=2, Amit=1
           -> Picks ROHIT (lowest load, even if offline)
    │
    v
[DB Save]  tickets (#101), assignments, ticket_events
           -> Mark Gmail SEEN
    │
    v
[10:30:25] Manager Feed: Rohit card turns ORANGE
    │
    v
[10:45]    Manager reassigns #101 -> AMIT (reassign_cnt=1)
    │
    v
[11:00]    Amit opens ticket -> In Progress (opened_at)
    │
    v
[11:40]    Amit solves -> Solved (solved_at, Done +1)
           (Or flags wrong dept -> saved to `feedback`)
```

### Outage Spike (`UPI Down`)

```text
12 UPI failure mails in 10 min (cos > 0.80, count >= 10)
    │
    v
1 Incident created -> All 12 grouped -> Manager Red Alert
    │
    v
Senior assigned -> On resolve, all 12 tickets bulk-closed
```

---

## 6. Database Tables Overview

```text
┌──────────────────────────┐  ┌──────────────────────────┐
│ departments              │  │ users                    │
├──────────────────────────┤  ├──────────────────────────┤
│ id, name                 │  │ id, name, email, role,   │
└────────────┬─────────────┘  │ dept_id, is_online,      │
             │                │ last_assigned_at         │
             │                └────────────┬─────────────┘
             └──────────────┬──────────────┘
                            v
┌────────────────────────────────────────────────────────┐
│ tickets                                                │
├────────────────────────────────────────────────────────┤
│ id, message_id, sender, subject, clean_text,           │
│ dept_id, priority, assigned_to, status, embedding,     │
│ incident_id, needs_review, opened_at, solved_at        │
└───────────────────────────┬────────────────────────────┘
                            │
        ┌───────────────────┼───────────────────┐
        v                   v                   v
┌────────────────┐ ┌─────────────────┐ ┌─────────────────┐
│ assignments    │ │ ticket_events   │ │ incidents       │
├────────────────┤ ├─────────────────┤ ├─────────────────┤
│ ticket_id,     │ │ ticket_id,      │ │ id, summary,    │
│ emp_id,        │ │ event,          │ │ status,         │
│ assigned_by,   │ │ created_at      │ │ senior_id       │
│ reason         │ └─────────────────┘ └─────────────────┘
└────────────────┘

┌──────────────────────────┐  ┌──────────────────────────┐
│ priority_rules           │  │ department_defaults      │
├──────────────────────────┤  ├──────────────────────────┤
│ keyword, priority        │  │ dept_id, priority        │
└──────────────────────────┘  └──────────────────────────┘

┌────────────────────────────────────────────────────────┐
│ feedback                                               │
├────────────────────────────────────────────────────────┤
│ text, predicted_dept, corrected_dept, used_at          │
└────────────────────────────────────────────────────────┘
```
