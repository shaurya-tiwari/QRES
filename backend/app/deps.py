"""
deps.py - API Security Guard (Dependencies)
-------------------------------------------
What this file does:
- Runs automatically before protected API endpoints to read the `Bearer` JWT token from the request header.
- Sets the user's `org_id` in the Postgres session (activating Row-Level Security) and confirms the user and organization are active and email-verified.
- Provides `require_admin` and `require_employee` guards so employees cannot access manager-only routes.
"""

from fastapi import Depends, HTTPException, status
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
import jwt
from sqlalchemy import text
from sqlalchemy.exc import DBAPIError
from sqlalchemy.orm import Session
from .auth import decode_token
from .db import get_db, raise_safe_db_http_error, run_with_db_retry, set_org_context

bearer_scheme = HTTPBearer()  # Shows "Authorize" lock button in Swagger (/docs)


def get_authenticated_user(
    creds: HTTPAuthorizationCredentials = Depends(bearer_scheme),
    db: Session = Depends(get_db),
) -> dict:
    """Validate JWT, bind org_id to DB transaction (RLS), and return active verified user."""
    try:
        payload = decode_token(creds.credentials)              # Verify signature, expiry, token_type & tv
        user_id = int(payload["sub"])                          # Extract user ID from token
        org_id = int(payload["org_id"])                        # Extract tenant org_id from token
        token_version = int(payload["tv"])                     # Extract session version for instant revocation
    except (jwt.PyJWTError, KeyError, TypeError, ValueError):
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid or expired token",
        )

    def _load_authenticated_user():
        # Keep SET LOCAL active on db (no rollback on success) so downstream endpoints stay RLS-scoped
        set_org_context(db, org_id)
        return db.execute(
            text(
                "SELECT u.id, u.org_id, u.name, u.email, u.role, u.post, u.department_id, "
                "       u.is_active, u.email_verified_at, u.must_change_password, "
                "       u.token_version, o.is_active AS org_is_active "
                "FROM users u "
                "JOIN organizations o ON o.id = u.org_id "
                "WHERE u.id = :id AND u.org_id = :org_id"
            ),
            {"id": user_id, "org_id": org_id},
        ).mappings().first()

    try:
        row = run_with_db_retry(db, _load_authenticated_user)
    except DBAPIError as db_error:
        raise_safe_db_http_error(db_error)

    if not row or not row["is_active"] or not row["org_is_active"]:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="User or organization is inactive",
        )

    if row["token_version"] != token_version:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Session expired. Please log in again.",
        )

    if row["email_verified_at"] is None:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Email not verified",
        )

    return dict(row)


def get_current_user(user: dict = Depends(get_authenticated_user)) -> dict:
    """Block normal API access until user replaces their temporary password."""
    if user["must_change_password"]:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Please change your temporary password before continuing",
        )
    return user


def require_admin(user: dict = Depends(get_current_user)) -> dict:
    """Allow only active, verified admins of the current organization."""
    if user["role"] != "admin":
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Admin access required",
        )
    return user


def require_employee(user: dict = Depends(get_current_user)) -> dict:
    """Allow only active, verified employees of the current organization."""
    if user["role"] != "employee":
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Employee access required",
        )
    return user
