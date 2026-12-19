"""
db.py - Database Gatekeeper
---------------------------
What this file does:
- Connects FastAPI to our Docker PostgreSQL database using the restricted `app_user` role.
- Opens a fresh DB session for each API request (`get_db`) and safely closes it when done.
- Sets the current company's `org_id` (`set_org_context`) so Postgres Row-Level Security keeps each company's data isolated.
"""

import os                                     # Read environment variables
from dotenv import load_dotenv                # Load variables from .env
from sqlalchemy import create_engine, text    # DB connection pool + safe SQL
from sqlalchemy.orm import Session, sessionmaker

load_dotenv()  # Load .env into os.environ

# FastAPI uses least-privilege app_user (never hardcode DB credentials in code)
APP_DATABASE_URL = os.getenv("APP_DATABASE_URL")
if not APP_DATABASE_URL:
    raise RuntimeError("APP_DATABASE_URL is missing in .env")

if APP_DATABASE_URL.startswith("postgresql://"):
    APP_DATABASE_URL = APP_DATABASE_URL.replace("postgresql://", "postgresql+psycopg2://", 1)

engine = create_engine(APP_DATABASE_URL, pool_pre_ping=True)
SessionLocal = sessionmaker(autocommit=False, autoflush=False, bind=engine)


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