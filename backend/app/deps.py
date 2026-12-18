from fastapi import Depends, HTTPException, status               # FastAPI helpers & HTTP errors
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer  # Read Bearer token header
import jwt                                                       # Catch invalid/expired JWT errors
from sqlalchemy import text                                      # Write raw SQL safely
from sqlalchemy.orm import Session                               # DB session type hint
from .auth import decode_token                                   # Verify JWT & get payload
from .db import get_db                                           # Get DB session per request

bearer_scheme = HTTPBearer()  # Tells Swagger (/docs) to show the "Authorize" lock button


def get_current_user(
    creds: HTTPAuthorizationCredentials = Depends(bearer_scheme),
    db: Session = Depends(get_db),
) -> dict:
    """Decode JWT token and fetch active user from PostgreSQL."""
    try:
        payload = decode_token(creds.credentials)  # Verify token signature & expiry
        user_id = int(payload["sub"])              # Extract user id
    except (jwt.PyJWTError, KeyError, ValueError):
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid or expired token",
        )

    # Fetch user from DB to make sure account still exists and is active
    row = db.execute(
        text(
            "SELECT id, name, email, role, post, department_id, is_active "
            "FROM users WHERE id = :id"
        ),
        {"id": user_id},
    ).mappings().first()

    if not row or not row["is_active"]:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="User not found or inactive",
        )
    return dict(row)


def require_admin(user: dict = Depends(get_current_user)) -> dict:
    """Allow only admin/manager users."""
    if user["role"] != "admin":
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Admin access required",
        )
    return user


def require_employee(user: dict = Depends(get_current_user)) -> dict:
    """Allow only employee users."""
    if user["role"] != "employee":
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Employee access required",
        )
    return user