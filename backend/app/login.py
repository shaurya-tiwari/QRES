"""
login.py - Shared Login Route (POST /auth/login)
------------------------------------------------
What this file does:
- Handles sign-in for both Admins and Employees across all companies from one shared login endpoint.
- Looks up the user by email, blocks locked/inactive/unverified accounts, checks the bcrypt password, and tracks failed attempts.
- Returns a signed JWT token (`access_token`) plus user `role` and `org_id` so the UI knows whether to open the Manager or Employee dashboard.
"""

from datetime import datetime, timezone                                         # Get current UTC time to compare locked_until
from fastapi import APIRouter, Depends, HTTPException                           # APIRouter splits routes; Depends injects DB; HTTPException sends 401/403/429
from pydantic import BaseModel, EmailStr, Field                                 # Validate incoming JSON body (email format + password length)
from sqlalchemy import text                                                     # Run parameterized SQL safely (prevents SQL injection)
from sqlalchemy.orm import Session                                              # Type hint for SQLAlchemy DB session
from .auth import create_access_token, verify_dummy_password, verify_password   # JWT token maker + bcrypt verify + timing-attack dummy check
from .db import get_db, set_org_context                                         # DB session gate + Postgres RLS tenant setter

router = APIRouter(prefix="/auth", tags=["Auth"])                               # Prefix all routes here with /auth & group in Swagger


class LoginRequest(BaseModel):                                                  # Blueprint for POST /auth/login request JSON
    email: EmailStr                                                             # Auto-validates email syntax (rejects bad emails with 422)
    password: str = Field(min_length=1, max_length=72)                          # Plain password (1-72 chars; bcrypt limit is 72 bytes)


@router.post("/login")                                                          # Full endpoint path: POST /auth/login
def login_user(login_body: LoginRequest, db: Session = Depends(get_db)):        # Opens a fresh DB session per request & closes it after
    """Authenticate any org's admin or employee and return an org-scoped JWT."""
    # Step 1: Look up user across all organizations (bypasses RLS safely via SECURITY DEFINER function)
    matched_user_record = db.execute(
        text("SELECT * FROM auth_lookup_user(:email)"),
        {"email": login_body.email},
    ).mappings().first()                                                        # Return first row as dict-like mapping (or None)

    # Step 2: Reject unknown email, deactivated user, or suspended organization
    if (
        not matched_user_record
        or not matched_user_record["out_is_active"]
        or not matched_user_record["out_org_active"]
    ):
        verify_dummy_password()                                                 # Spend ~150ms bcrypt time so attackers can't guess valid emails by timing
        raise HTTPException(status_code=401, detail="Invalid email or password")

    # Step 3: Check brute-force lock (5 wrong passwords = 15 min cooldown)
    current_utc_time = datetime.now(timezone.utc)
    account_locked_until = matched_user_record["out_locked_until"]
    if account_locked_until and account_locked_until > current_utc_time:
        raise HTTPException(status_code=429, detail="Account temporarily locked. Try again later.")

    # Step 4: Verify entered password against saved bcrypt hash & update fail counter in DB
    is_password_valid = verify_password(
        login_body.password,
        matched_user_record["out_password_hash"],
    )
    db.execute(
        text("SELECT record_login(:user_id, :login_succeeded)"),                # Resets fail count to 0 on success, or increments (+ locks at 5)
        {
            "user_id": matched_user_record["out_user_id"],
            "login_succeeded": is_password_valid,
        },
    )
    db.commit()                                                                 # Persist login attempt count even if password was wrong

    if not is_password_valid:
        raise HTTPException(status_code=401, detail="Invalid email or password")

    # Step 5: Block unverified accounts (admin must verify email after signup)
    if not matched_user_record["out_email_verified"]:
        raise HTTPException(status_code=403, detail="Please verify your email before logging in")

    # Step 6: Bind org_id to DB session (RLS), fetch user's display name, and sign JWT token
    user_org_id = matched_user_record["out_org_id"]
    user_id = matched_user_record["out_user_id"]
    set_org_context(db, user_org_id)                                            # Activates FORCE RLS for this org only

    user_profile = db.execute(
        text("SELECT name FROM users WHERE id = :user_id"),                     # Allowed now because app.current_org_id is set
        {"user_id": user_id},
    ).mappings().first()

    jwt_access_token = create_access_token(                                   # Signed JWT containing user_id, org_id, role, expiry (24h)
        user_id=user_id,
        org_id=user_org_id,
        role=matched_user_record["out_role"],
        email=login_body.email,
    )
    return {
        "access_token": jwt_access_token,                                       # Frontend stores this & sends it as Bearer token
        "token_type": "bearer",
        "must_change_password": matched_user_record["out_must_change_password"],# True on employee's first login (added by admin)
        "user": {
            "id": user_id,
            "org_id": user_org_id,
            "name": user_profile["name"] if user_profile else "",
            "email": login_body.email,
            "role": matched_user_record["out_role"],                            # Frontend routes admin -> Manager UI, employee -> Queue UI
        },
    }