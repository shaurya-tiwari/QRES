"""
login.py - Shared Login Route (POST /auth/login)
------------------------------------------------
What this file does:
- Handles sign-in for both Admins and Employees across all companies from one shared login endpoint.
- Looks up the user by email, blocks locked/inactive/unverified accounts, checks the bcrypt password, and tracks failed attempts.
- Returns a signed JWT token (`access_token`) plus user `role` and `org_id` so the UI knows whether to open the Manager or Employee dashboard.
"""

from datetime import datetime, timezone                                         # Get current UTC time to compare locked_until
import threading                                                                # Striped semaphores + bounded lock cache for burst protection
import zlib                                                                     # Deterministic email-to-bucket hash across requests
from fastapi import APIRouter, Depends, HTTPException                           # APIRouter splits routes; Depends injects DB; HTTPException sends 401/403/429
from pydantic import BaseModel, Field                                           # Validate incoming JSON body (email format + password length)
from sqlalchemy import text                                                     # Run parameterized SQL safely (prevents SQL injection)
from sqlalchemy.exc import DBAPIError                                           # Catch Postgres lock/timeout errors cleanly
from sqlalchemy.orm import Session                                              # Type hint for SQLAlchemy DB session
from .auth import (                                                             # JWT, bcrypt hash/verify, timing guard & validators
    NewPasswordStr,
    NormalizedEmailStr,
    create_access_token,
    hash_password,
    verify_dummy_password,
    verify_password,
)
from .db import (                                                               # DB session, RLS, retry & safe error helpers
    get_db,
    raise_safe_db_http_error,
    run_with_db_retry,
    set_org_context,
)
from .deps import get_authenticated_user                                        # Allows logged-in user even if temp password pending

router = APIRouter(prefix="/auth", tags=["Auth"])                               # Prefix all routes here with /auth & group in Swagger

# 256 fixed semaphore buckets: caps per-email parallel bcrypts at 5 without memory leaks
_EMAIL_AUTH_SEMAPHORES = [threading.BoundedSemaphore(5) for _ in range(256)]
_LOCKED_CACHE_GUARD = threading.Lock()                                          # Thread-safe lock protecting _LOCKED_UNTIL_CACHE
_LOCKED_UNTIL_CACHE: dict[str, datetime] = {}                                   # Short-circuit locked emails before DB/bcrypt


def _get_email_semaphore(email_key: str) -> threading.BoundedSemaphore:
    """Map an email consistently to one of 256 fixed concurrency buckets."""
    return _EMAIL_AUTH_SEMAPHORES[zlib.crc32(email_key.encode("utf-8")) & 0xFF]


def _raise_if_cached_locked(email_key: str) -> None:
    """Return 429 immediately if email is locked, skipping DB query and ~150ms bcrypt."""
    now_utc = datetime.now(timezone.utc)
    with _LOCKED_CACHE_GUARD:
        locked_until = _LOCKED_UNTIL_CACHE.get(email_key)
        if not locked_until:
            return
        if locked_until > now_utc:
            raise HTTPException(status_code=429, detail="Account temporarily locked. Try again later.")
        _LOCKED_UNTIL_CACHE.pop(email_key, None)                                # Auto-clean expired lock entries


def _cache_email_lock(email_key: str, locked_until: datetime | None) -> None:
    """Save active lock timestamp in bounded memory, or clear it on successful login."""
    with _LOCKED_CACHE_GUARD:
        if not locked_until:
            _LOCKED_UNTIL_CACHE.pop(email_key, None)
            return
        if len(_LOCKED_UNTIL_CACHE) >= 10000:                                    # Cap cache size against random-email flood
            _LOCKED_UNTIL_CACHE.clear()
        _LOCKED_UNTIL_CACHE[email_key] = locked_until


class LoginRequest(BaseModel):                                                  # Blueprint for POST /auth/login request JSON
    email: NormalizedEmailStr                                                   # Validated & lowercased so JWT/response casing never mismatches DB
    password: str = Field(min_length=1, max_length=72)                          # Plain password (1-72 chars; bcrypt limit is 72 bytes)


@router.post("/login")                                                          # Full endpoint path: POST /auth/login
def login_user(login_body: LoginRequest, db: Session = Depends(get_db)):        # Opens a fresh DB session per request & closes it after
    """Authenticate any org's admin or employee and return an org-scoped JWT."""
    email_key = login_body.email                                                # Already trimmed & lowercased by NormalizedEmailStr
    _raise_if_cached_locked(email_key)                                          # Instant 429 with 0 DB & 0 bcrypt if already locked

    email_semaphore = _get_email_semaphore(email_key)
    if not email_semaphore.acquire(timeout=5.0):                                # Allow <=5 concurrent bcrypts per email (stops 20x wrong-pw stampede)
        raise HTTPException(status_code=429, detail="Too many concurrent login attempts. Try again shortly.")

    try:
        _raise_if_cached_locked(email_key)                                      # Re-check after waking up so queued #6-#20 skip DB & bcrypt

        # Step 1: Look up user across all organizations & release DB connection before ~150ms bcrypt
        def _lookup_user():
            row = db.execute(
                text("SELECT * FROM auth_lookup_user(:email)"),
                {"email": login_body.email},
            ).mappings().first()                                                # Copy row before releasing DB session
            result = dict(row) if row else None
            db.rollback()                                                       # End read txn & return connection to pool immediately
            return result

        try:
            matched_user_record = run_with_db_retry(db, _lookup_user)           # Retry on transient lock/deadlock
        except DBAPIError as db_error:
            raise_safe_db_http_error(db_error)                                  # Return safe 503/400 instead of 500 crash

        # Step 2: Reject unknown email, deactivated user, or suspended organization
        if (
            not matched_user_record
            or not matched_user_record["out_is_active"]
            or not matched_user_record["out_org_active"]
        ):
            verify_dummy_password()                                             # Spend ~150ms bcrypt time (with 0 DB connections held)
            raise HTTPException(status_code=401, detail="Invalid email or password")

        # Step 3: Check brute-force lock (and cache it so queued burst threads also return early 429)
        current_utc_time = datetime.now(timezone.utc)
        account_locked_until = matched_user_record["out_locked_until"]
        if account_locked_until and account_locked_until > current_utc_time:
            _cache_email_lock(email_key, account_locked_until)
            raise HTTPException(status_code=429, detail="Account temporarily locked. Try again later.")

        # Step 4: Verify entered password (CPU-only, no DB connection held) & record attempt with retry
        is_password_valid = verify_password(
            login_body.password,
            matched_user_record["out_password_hash"],
        )

        def _record_login_attempt():
            db.execute(
                text("SELECT record_login(:user_id, :login_succeeded)"),        # Lock-free on clean valid logins; resets or locks on failures
                {
                    "user_id": matched_user_record["out_user_id"],
                    "login_succeeded": is_password_valid,
                },
            )
            locked_now = None
            if not is_password_valid:
                lock_row = db.execute(
                    text("SELECT out_locked_until FROM auth_lookup_user(:email)"),
                    {"email": login_body.email},
                ).mappings().first()                                          # Check inside same txn if this failure triggered lock
                locked_now = lock_row["out_locked_until"] if lock_row else None
            db.commit()                                                         # Persist attempt & return connection to pool
            return locked_now

        try:
            updated_locked_until = run_with_db_retry(db, _record_login_attempt)
        except DBAPIError as db_error:
            raise_safe_db_http_error(db_error)

        if not is_password_valid:
            if updated_locked_until and updated_locked_until > datetime.now(timezone.utc):
                _cache_email_lock(email_key, updated_locked_until)            # Blocks waiting threads #6-#20 with 429 (0 bcrypt CPU)
                raise HTTPException(status_code=429, detail="Account temporarily locked. Try again later.")
            raise HTTPException(status_code=401, detail="Invalid email or password")

        _cache_email_lock(email_key, None)                                      # Clear any expired/stale cache entry on success
    finally:
        email_semaphore.release()                                               # Always release bucket slot before profile fetch/exit

    # Step 5: Block unverified accounts (admin must verify email after signup)
    if not matched_user_record["out_email_verified"]:
        raise HTTPException(status_code=403, detail="Please verify your email before logging in")

    # Step 6: Bind org_id to DB session (RLS), fetch user's display name, and sign JWT token
    user_org_id = matched_user_record["out_org_id"]
    user_id = matched_user_record["out_user_id"]

    def _fetch_user_profile():
        set_org_context(db, user_org_id)                                        # Activates FORCE RLS for this org only
        row = db.execute(
            text("SELECT name FROM users WHERE id = :user_id"),                 # Allowed now because app.current_org_id is set
            {"user_id": user_id},
        ).mappings().first()
        profile = dict(row) if row else None
        db.rollback()                                                           # Release connection back to pool cleanly
        return profile

    try:
        user_profile = run_with_db_retry(db, _fetch_user_profile)
    except DBAPIError as db_error:
        raise_safe_db_http_error(db_error)

    jwt_access_token = create_access_token(                                   # Signed JWT containing user_id, org_id, role, tv, expiry (24h)
        user_id=user_id,
        org_id=user_org_id,
        role=matched_user_record["out_role"],
        email=login_body.email,
        token_version=matched_user_record["out_token_version"],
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


class ChangePasswordRequest(BaseModel):                                         # JSON body for POST /auth/change-password
    current_password: str = Field(min_length=1, max_length=72)                  # Existing/temporary password
    new_password: NewPasswordStr                                                # New password (8-72 chars & <=72 UTF-8 bytes)


@router.post("/change-password")                                                # Unlocked even when must_change_password=True
def change_password(
    password_body: ChangePasswordRequest,
    current_user: dict = Depends(get_authenticated_user),                       # Verifies JWT + org RLS without blocking temp-password users
    db: Session = Depends(get_db),
):
    """Allow logged-in user to replace their temporary/old password with a new one."""
    if password_body.new_password == password_body.current_password:
        raise HTTPException(status_code=400, detail="New password must be different from current password")

    # Step 1: Fetch password hash & lockout state, then release DB connection before ~300ms bcrypt
    def _lookup_auth_record():
        row = db.execute(
            text("SELECT out_password_hash, out_locked_until FROM auth_lookup_user(:email)"),
            {"email": current_user["email"]},
        ).mappings().first()
        record = dict(row) if row else None
        db.rollback()                                                           # Release DB pool slot before CPU-heavy bcrypt
        return record

    try:
        auth_record = run_with_db_retry(db, _lookup_auth_record)
    except DBAPIError as db_error:
        raise_safe_db_http_error(db_error)

    # Step 2: Check brute-force lock before touching bcrypt
    current_utc_time = datetime.now(timezone.utc)
    if auth_record and auth_record["out_locked_until"] and auth_record["out_locked_until"] > current_utc_time:
        raise HTTPException(status_code=429, detail="Account temporarily locked. Try again later.")

    # Step 3: Verify current_password (CPU-only, 0 DB held); record & reject on mismatch
    is_current_valid = bool(
        auth_record and verify_password(password_body.current_password, auth_record["out_password_hash"])
    )
    if not is_current_valid:
        def _record_failed_change():
            db.execute(
                text("SELECT record_login(:user_id, false)"),
                {"user_id": current_user["id"]},
            )
            db.commit()

        try:
            run_with_db_retry(db, _record_failed_change)
        except DBAPIError as db_error:
            raise_safe_db_http_error(db_error)
        raise HTTPException(status_code=401, detail="Current password is incorrect")

    # Step 4: Hash new password (0 DB held), then atomically update password + bump token_version
    new_password_hash = hash_password(password_body.new_password)

    def _apply_password_change():
        db.execute(
            text("SELECT record_login(:user_id, true)"),                        # Clear any prior failed tries
            {"user_id": current_user["id"]},
        )
        set_org_context(db, current_user["org_id"])                             # Bind org_id for RLS-protected UPDATE
        new_tv = db.execute(
            text(
                "UPDATE users "
                "SET password_hash = :new_hash, must_change_password = FALSE, "
                "    token_version = token_version + 1 "
                "WHERE id = :user_id AND org_id = :org_id "
                "RETURNING token_version"
            ),
            {
                "new_hash": new_password_hash,
                "user_id": current_user["id"],
                "org_id": current_user["org_id"],
            },
        ).scalar()
        db.commit()
        return new_tv

    try:
        new_token_version = run_with_db_retry(db, _apply_password_change)
    except DBAPIError as db_error:
        raise_safe_db_http_error(db_error)

    # Issue a fresh JWT with the bumped token_version; all older JWTs immediately fail with 401
    fresh_access_token = create_access_token(
        user_id=current_user["id"],
        org_id=current_user["org_id"],
        role=current_user["role"],
        email=str(current_user["email"]).lower(),                               # Keep JWT email claim canonical lowercase even for legacy rows
        token_version=new_token_version,
    )
    return {
        "message": "Password changed successfully",
        "must_change_password": False,
        "access_token": fresh_access_token,
        "token_type": "bearer",
    }