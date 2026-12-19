"""
main.py - FastAPI Entry Point (Main Switchboard)
------------------------------------------------
What this file does:
- Starts the Qres web server (`uvicorn backend.app.main:app`) and generates Swagger UI (`/docs`).
- Connects modular route files (`login.py`, `manager.py`) into one app.
- Exposes public onboarding endpoints: `/health`, `/auth/signup-workspace` (create company + admin), and `/auth/verify-email` (confirm email token).
"""

import hashlib                                              # SHA-256 hash for verify tokens (DB stores hash, not raw)
import secrets                                              # Cryptographic random token generator
from fastapi import Depends, FastAPI, HTTPException, status # Web app, DI (Depends), and HTTP errors/codes
from pydantic import BaseModel, EmailStr, Field             # Auto-validate incoming JSON body (422 on bad input)
from sqlalchemy import text                                 # Parameterized SQL (prevents SQL injection)
from sqlalchemy.exc import IntegrityError                   # Catch DB unique violations (duplicate email/slug)
from sqlalchemy.orm import Session                          # Type hint for DB session
from .auth import hash_password                             # bcrypt hasher from backend/app/auth.py
from .db import get_db                                      # Per-request DB session from backend/app/db.py
from .login import router as login_router                     # Mount /auth/login route from login.py
from .manager import router as manager_router                 # Mount /manager/employees route

app = FastAPI(title="Qres Multi-Tenant API", version="0.2.0")  # Creates API server + Swagger UI (/docs)
app.include_router(login_router)                              # Register routes from login.py into main app
app.include_router(manager_router)                            # Register manager routes

class WorkspaceSignupRequest(BaseModel):                    # Blueprint for POST /auth/signup-workspace JSON
    org_name: str = Field(min_length=2, max_length=100)     # Company display name (2-100 chars)
    slug: str = Field(pattern=r"^[a-z0-9][a-z0-9-]{1,38}[a-z0-9]$")  # URL-safe workspace id (e.g. acme-corp)
    admin_name: str = Field(min_length=1, max_length=100)   # First workspace admin's full name
    email: EmailStr                                         # Validated email (shared login across all orgs)
    password: str = Field(min_length=8, max_length=72)      # 8-72 chars (bcrypt limit is 72 bytes)


@app.get("/health")                                         # Liveness check route for Docker / Render
def health():
    return {"status": "ok"}


@app.post("/auth/signup-workspace", status_code=status.HTTP_201_CREATED)
def signup_workspace(body: WorkspaceSignupRequest, db: Session = Depends(get_db)):
    """Create a new company workspace, seed 5 depts + rules, and create its admin."""
    raw_token = secrets.token_urlsafe(32)                   # Sent to user for /auth/verify-email
    token_hash = hashlib.sha256(raw_token.encode()).digest()  # Saved as BYTEA in email_verification_tokens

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
    except IntegrityError:
        db.rollback()                                       # Undo failed transaction cleanly
        raise HTTPException(status_code=409, detail="Workspace slug or email already exists")

    # In production, email raw_token to user; returned here for local Swagger testing
    return {
        "org_id": row["out_org_id"],
        "user_id": row["out_user_id"],
        "message": "Workspace created. Verify email before logging in.",
        "dev_verify_token": raw_token,                      # Copy this to test POST /auth/verify-email next
    }

class VerifyEmailRequest(BaseModel):                       # JSON body for email verification
    token: str = Field(min_length=10)                       # Raw dev_verify_token from signup


@app.post("/auth/verify-email")                             # Confirm user email with single-use token
def verify_email(body: VerifyEmailRequest, db: Session = Depends(get_db)):
    """Verify workspace admin email using the SHA-256 hashed token."""
    token_hash = hashlib.sha256(body.token.encode()).digest()  # Hash raw token to match DB BYTEA
    user_id = db.execute(
        text("SELECT verify_email(:token_hash)"),           # Marks token used_at & sets email_verified_at
        {"token_hash": token_hash},
    ).scalar()                                              # Returns user_id if valid, else None
    db.commit()                                             # Save verification permanently

    if not user_id:                                         # None = expired, wrong, or already used
        raise HTTPException(status_code=400, detail="Invalid or expired verification token")
    return {"verified": True, "user_id": user_id}