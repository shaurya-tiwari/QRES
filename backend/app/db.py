"""
db.py - Database Gatekeeper
---------------------------
What this file does:
- Connects FastAPI to our Docker PostgreSQL database using the restricted `app_user` role.
- Opens a fresh DB session for each API request (`get_db`) and safely closes it when done.
- Sets the current company's `org_id` (`set_org_context`) so Postgres Row-Level Security keeps each company's data isolated.
"""

import logging                                  # Log unexpected DB errors on server only
import os                                       # Read environment variables
import random                                   # Jitter for deadlock/lock-timeout backoff
import time                                     # Short sleep between DB retries
from dotenv import load_dotenv                  # Load variables from .env
from fastapi import HTTPException               # Return clean, safe HTTP errors
from sqlalchemy import create_engine, text      # DB connection pool + safe SQL
from sqlalchemy.exc import DBAPIError           # Catch Postgres SQLSTATE errors
from sqlalchemy.orm import Session, sessionmaker

load_dotenv()  # Load .env into os.environ
logger = logging.getLogger(__name__)

# FastAPI uses least-privilege app_user (never hardcode DB credentials in code)
APP_DATABASE_URL = os.getenv("APP_DATABASE_URL")
if not APP_DATABASE_URL:
    raise RuntimeError("APP_DATABASE_URL is missing in .env")

if APP_DATABASE_URL.startswith("postgresql://"):
    APP_DATABASE_URL = APP_DATABASE_URL.replace("postgresql://", "postgresql+psycopg2://", 1)

# Env-tunable pool per uvicorn worker: default max 20 (4 workers x 20 = 80 < Postgres 100 limit)
DB_POOL_SIZE = max(1, int(os.getenv("DB_POOL_SIZE", "10")))
DB_MAX_OVERFLOW = max(0, int(os.getenv("DB_MAX_OVERFLOW", "10")))
DB_POOL_TIMEOUT = max(1, int(os.getenv("DB_POOL_TIMEOUT", "15")))

# Bounded per-worker pool + Postgres timeouts matching schema_mt.sql recommendations
engine = create_engine(
    APP_DATABASE_URL,
    pool_pre_ping=True,
    pool_size=DB_POOL_SIZE,
    max_overflow=DB_MAX_OVERFLOW,
    pool_timeout=DB_POOL_TIMEOUT,
    pool_recycle=1800,
    connect_args={"options": "-c statement_timeout=10000 -c idle_in_transaction_session_timeout=15000"},
)
SessionLocal = sessionmaker(autocommit=False, autoflush=False, bind=engine)

# Safe mapping from custom schema_mt.sql SQLSTATE codes -> HTTP status + public message
_SAFE_DB_ERRORS = {
    "TK001": (409, "Record was modified by someone else. Please refresh and retry."),
    "TK002": (400, "This action is not allowed in the ticket's current state."),
    "TK003": (400, "Target user is not an active employee in this organization."),
    "TK004": (403, "You do not have permission to perform this action."),
    "TK005": (400, "Invalid ticket status transition."),
    "TK006": (404, "Requested record was not found."),
    "TK009": (403, "Audit history cannot be modified or deleted."),
    "TK010": (500, "Missing tenant organization context."),
    "TK011": (400, "Cannot remove or deactivate the last active admin."),
    "40P01": (503, "System is busy (deadlock). Please retry in a moment."),
    "55P03": (503, "System is busy (lock timeout). Please retry in a moment."),
    "57014": (504, "Request took too long. Please try again."),
}


def get_db():
    """Open a DB session per request, rollback on error, and always close."""
    db = SessionLocal()
    try:
        yield db
    except Exception:
        db.rollback()
        raise
    finally:
        db.close()


def set_org_context(db: Session, org_id: int) -> None:
    """Set transaction-local tenant org_id (clears automatically on commit/rollback)."""
    db.execute(
        text("SELECT set_config('app.current_org_id', :org_id, true)"),
        {"org_id": str(int(org_id))},
    )


def run_with_db_retry(db: Session, fn, max_attempts: int = 3):
    """Retry a DB transaction on transient deadlock (40P01) or lock timeout (55P03)."""
    for attempt in range(max_attempts):
        try:
            return fn()
        except DBAPIError as exc:
            db.rollback()
            sqlstate = getattr(exc.orig, "pgcode", None)
            if sqlstate in ("40P01", "55P03") and attempt < max_attempts - 1:
                time.sleep(0.05 * (2**attempt) + random.uniform(0, 0.05))
                continue
            raise


def raise_safe_db_http_error(exc: DBAPIError) -> None:
    """Convert raw Postgres errors to safe HTTP errors without leaking schema details."""
    sqlstate = getattr(exc.orig, "pgcode", None)
    if sqlstate in _SAFE_DB_ERRORS:
        status_code, message = _SAFE_DB_ERRORS[sqlstate]
        raise HTTPException(status_code=status_code, detail=message)
    logger.exception("Unhandled DB error (sqlstate=%s)", sqlstate)
    raise HTTPException(status_code=400, detail="Database request could not be completed.")