"""
auth.py - Password & JWT Security Toolkit
-----------------------------------------
What this file does:
- Turns plain passwords into secure bcrypt hashes (`hash_password`) and checks them at login (`verify_password`).
- Runs a dummy password check (`verify_dummy_password`) on unknown emails so attackers cannot guess registered emails by timing.
- Creates and verifies signed 24-hour JWT login tokens (`create_access_token`, `decode_token`) containing `user_id`, `org_id`, and `role`.
"""

import os                                           # Read environment variables
from datetime import datetime, timedelta, timezone  # Token issued/expiry timestamps
from typing import Annotated                        # Attach custom validators to Pydantic types
import jwt                                          # Create and verify JWT tokens
from dotenv import load_dotenv                      # Load variables from .env
from passlib.context import CryptContext            # Secure bcrypt password hashing
from pydantic import AfterValidator, BeforeValidator, EmailStr, Field  # Shared email & password validators

load_dotenv()  # Load .env into os.environ

# Fail loudly if JWT_SECRET is missing or too short (never hardcode a fallback secret)
JWT_SECRET = os.getenv("JWT_SECRET")
if not JWT_SECRET or len(JWT_SECRET.encode("utf-8")) < 32:
    raise RuntimeError("JWT_SECRET must be set in .env and be at least 32 bytes long")

JWT_ALGORITHM = "HS256"
ACCESS_TOKEN_EXPIRE_HOURS = 24

pwd_context = CryptContext(schemes=["bcrypt"], deprecated="auto")
# Precomputed once at startup so unknown-email logins spend the same ~150ms bcrypt time
_DUMMY_BCRYPT_HASH = pwd_context.hash("timing-attack-protection-dummy")


def _check_bcrypt_byte_limit(password: str) -> str:
    """Reject passwords >72 UTF-8 bytes (e.g. emojis/Hindi) cleanly at Pydantic validation."""
    if len(password.encode("utf-8")) > 72:
        raise ValueError("Password cannot exceed 72 bytes in UTF-8")
    return password


# Reusable Pydantic type: enforces 8-72 chars AND <=72 UTF-8 bytes everywhere
NewPasswordStr = Annotated[str, Field(min_length=8, max_length=72), AfterValidator(_check_bcrypt_byte_limit)]

# Reusable Pydantic type: trims accidental spaces, validates email, and lowercases consistently
NormalizedEmailStr = Annotated[
    EmailStr,
    BeforeValidator(lambda v: v.strip() if isinstance(v, str) else v),
    AfterValidator(lambda v: str(v).lower()),
]


def hash_password(password: str) -> str:
    """Hash a plain password with bcrypt (reject >72-byte passwords to avoid silent truncation)."""
    if len(password.encode("utf-8")) > 72:
        raise ValueError("Password cannot exceed 72 bytes")
    return pwd_context.hash(password)


def verify_password(plain_password: str, password_hash: str) -> bool:
    """Check if plain password matches saved bcrypt hash."""
    if not plain_password or not password_hash or len(plain_password.encode("utf-8")) > 72:
        return False
    return pwd_context.verify(plain_password, password_hash)


def verify_dummy_password() -> None:
    """Spend the same bcrypt time on unknown emails to prevent timing-based user enumeration."""
    pwd_context.verify("dummy-password", _DUMMY_BCRYPT_HASH)


def create_access_token(
    user_id: int, org_id: int, role: str, email: str, token_version: int = 1
) -> str:
    """Create a signed multi-tenant JWT access token (includes user_id, org_id, role, token_version)."""
    now = datetime.now(timezone.utc)
    payload = {
        "sub": str(user_id),
        "org_id": int(org_id),
        "role": role,
        "email": email,
        "tv": int(token_version),                      # Increments on password change to revoke old tokens
        "token_type": "access",
        "iat": now,
        "exp": now + timedelta(hours=ACCESS_TOKEN_EXPIRE_HOURS),
    }
    return jwt.encode(payload, JWT_SECRET, algorithm=JWT_ALGORITHM)


def decode_token(token: str) -> dict:
    """Verify JWT signature, expiry, and token_type before returning claims."""
    payload = jwt.decode(token, JWT_SECRET, algorithms=[JWT_ALGORITHM])
    if payload.get("token_type") != "access":
        raise jwt.InvalidTokenError("Invalid token type")
    if "sub" not in payload or "org_id" not in payload or "tv" not in payload:
        raise jwt.InvalidTokenError("Missing required claims")
    return payload
