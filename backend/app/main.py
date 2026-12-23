"""
main.py - FastAPI Entry Point (Main Switchboard)
------------------------------------------------
What this file does:
- Starts the Qres web server (`uvicorn backend.app.main:app`) and generates Swagger UI (`/docs`).
- Connects modular route files (`login.py`, `manager.py`) into one app.
- Exposes public onboarding endpoints: `/health`, `/auth/signup-workspace` (create company + admin), `/auth/verify-email` (confirm email token), and `/auth/resend-verification` (60s cooldown, anti-enumeration).
"""

import hashlib                                              # SHA-256 hash for verify tokens (DB stores hash, not raw)
import os                                                   # Read APP_ENV from environment
import secrets                                              # Cryptographic random token generator
from typing import Annotated                                # Attach strip+length constraints to Pydantic fields
from dotenv import load_dotenv                              # Load .env variables on startup
from fastapi import Depends, FastAPI, HTTPException, status # Web app, DI (Depends), and HTTP errors/codes
from pydantic import BaseModel, Field, StringConstraints  # Auto-validate incoming JSON body (422 on bad input)
from sqlalchemy import text                                 # Parameterized SQL (prevents SQL injection)
from sqlalchemy.exc import DBAPIError, IntegrityError       # Catch DB errors + duplicate email/slug violations
from sqlalchemy.orm import Session                          # Type hint for DB session
from .auth import NewPasswordStr, NormalizedEmailStr, hash_password  # Shared email/password validators & bcrypt hasher
from .db import get_db, raise_safe_db_http_error, run_with_db_retry  # Per-request DB session, retry & safe errors
from .login import router as login_router                     # Mount /auth/login route from login.py
from .manager import router as manager_router                 # Mount /manager/employees route

load_dotenv()                                               # Load .env before reading APP_ENV
APP_ENV = os.getenv("APP_ENV", "production").lower()        # Fail-closed: defaults to "production" if unset
IS_DEV = APP_ENV == "dev"                                   # Only True on local dev when APP_ENV=dev

app = FastAPI(                                              # Creates API server; hides Swagger/OpenAPI in production
    title="Qres Multi-Tenant API",
    version="0.2.0",
    docs_url="/docs" if IS_DEV else None,
    redoc_url="/redoc" if IS_DEV else None,
    openapi_url="/openapi.json" if IS_DEV else None,
)
app.include_router(login_router)                              # Register routes from login.py into main app
app.include_router(manager_router)                            # Register manager routes

class WorkspaceSignupRequest(BaseModel):                    # Blueprint for POST /auth/signup-workspace JSON
    org_name: Annotated[str, StringConstraints(strip_whitespace=True, min_length=2, max_length=100)]     # Trims & rejects blank "  " names (422)
    slug: str = Field(pattern=r"^[a-z0-9][a-z0-9-]{1,38}[a-z0-9]$")  # URL-safe workspace id (e.g. acme-corp)
    admin_name: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=100)]   # Trims & rejects blank "   " names (422)
    email: NormalizedEmailStr                               # Validated & lowercased email (consistent in DB/JWT)
    password: NewPasswordStr                                # 8-72 chars & <=72 UTF-8 bytes (bcrypt safe)


@app.get("/health")                                         # Liveness check route for Docker / Render (async = never blocked by bcrypt threads)
async def health():
    return {"status": "ok"}


def _new_verification_token() -> tuple[str, bytes]:         # Shared helper for signup & resend-verification
    """Generate a URL-safe verification token and its SHA-256 DB digest."""
    raw_token = secrets.token_urlsafe(32)
    return raw_token, hashlib.sha256(raw_token.encode()).digest()


@app.post("/auth/signup-workspace", status_code=status.HTTP_201_CREATED)
def signup_workspace(body: WorkspaceSignupRequest, db: Session = Depends(get_db)):
    """Create a new company workspace, seed 5 depts + rules, and create its admin."""
    raw_token, token_hash = _new_verification_token()       # Raw sent to user; SHA-256 digest saved in DB

    try:
        pw_hash = hash_password(body.password)              # Hash admin password via auth.py (bcrypt)
        row = db.execute(                                   # Call schema_mt.sql atomic signup function
            text(
                "SELECT out_org_id, out_user_id FROM signup_workspace("
                "  :org_name, :slug, :admin_name, :email, :pw_hash, :token_hash"
                ")"
            ),
            {
                "org_name": body.org_name,
                "slug": body.slug.lower(),                  # Force lowercase slug
                "admin_name": body.admin_name,
                "email": body.email,
                "pw_hash": pw_hash,
                "token_hash": token_hash,
            },
        ).mappings().first()                                # Return row as dict-like mapping
        db.commit()                                         # Persist org + 5 depts + 8 rules + admin in Postgres
    except IntegrityError as integrity_error:
        db.rollback()                                       # Undo failed transaction cleanly
        if getattr(integrity_error.orig, "pgcode", None) == "23505":
            raise HTTPException(status_code=409, detail="Workspace slug or email already exists")
        raise_safe_db_http_error(integrity_error)           # Non-unique CHECK/FK failures map to safe 400 (never fake 409)
    except DBAPIError as db_error:
        db.rollback()                                       # Catch timeouts/locks safely without leaking schema
        raise_safe_db_http_error(db_error)

    # In production, dispatch raw_token via email only—NEVER expose it in the HTTP response
    response_payload = {
        "org_id": row["out_org_id"],
        "user_id": row["out_user_id"],
        "message": "Workspace created. Check your email to verify before logging in.",
    }
    if IS_DEV:
        response_payload["dev_verify_token"] = raw_token    # Local Swagger testing only (APP_ENV=dev)
    return response_payload

class VerifyEmailRequest(BaseModel):                       # JSON body for email verification
    token: str = Field(min_length=10)                       # Raw dev_verify_token from signup


@app.post("/auth/verify-email")                             # Confirm user email with single-use token
def verify_email(body: VerifyEmailRequest, db: Session = Depends(get_db)):
    """Verify workspace admin email using the SHA-256 hashed token."""
    token_hash = hashlib.sha256(body.token.encode()).digest()  # Hash raw token to match DB BYTEA
    try:
        user_id = db.execute(
            text("SELECT verify_email(:token_hash)"),       # Marks token used_at & sets email_verified_at
            {"token_hash": token_hash},
        ).scalar()                                          # Returns user_id if valid, else None
        db.commit()                                         # Save verification permanently
    except DBAPIError as db_error:
        db.rollback()
        raise_safe_db_http_error(db_error)                  # Safe HTTP error on DB timeout/deadlock

    if not user_id:                                         # None = expired, wrong, or already used
        raise HTTPException(status_code=400, detail="Invalid or expired verification token")
    return {"verified": True, "user_id": user_id}


class ResendVerificationRequest(BaseModel):               # JSON body for resending verification email
    email: NormalizedEmailStr                               # Validated & lowercased lookup email (anti-enumeration)


@app.post("/auth/resend-verification")                    # Re-issue verification token (60s cooldown, revokes old tokens)
def resend_verification(body: ResendVerificationRequest, db: Session = Depends(get_db)):
    """Mint a new single-use verification token safely without leaking email existence."""
    raw_token, token_hash = _new_verification_token()

    def _issue_token():
        user_id = db.execute(
            text("SELECT resend_verification_token(:email, :token_hash)"),
            {"email": body.email, "token_hash": token_hash},
        ).scalar()
        db.commit()
        return user_id

    try:
        issued_user_id = run_with_db_retry(db, _issue_token)
    except DBAPIError as db_error:
        raise_safe_db_http_error(db_error)

    # Identical response for unknown, verified, or cooldown-throttled emails (anti-enumeration)
    response_payload = {
        "message": "If this account exists and awaits verification, a new verification link has been sent.",
    }
    if IS_DEV and issued_user_id:
        response_payload["dev_verify_token"] = raw_token    # Local Swagger testing only when a fresh token is created
    return response_payload