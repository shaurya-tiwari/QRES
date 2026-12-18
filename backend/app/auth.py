import os                                           # Read environment variables
from datetime import datetime, timedelta, timezone  # Token issued/expiry timestamps
import jwt                                          # Create and verify JWT tokens
from dotenv import load_dotenv                      # Load variables from .env
from passlib.context import CryptContext            # Secure bcrypt password hashing

load_dotenv()  # Load .env into os.environ

# Fail loudly if JWT_SECRET is missing or too short (never hardcode a fallback secret)
JWT_SECRET = os.getenv("JWT_SECRET")
if not JWT_SECRET or len(JWT_SECRET.encode("utf-8")) < 32:
    raise RuntimeError("JWT_SECRET must be set in .env and be at least 32 bytes long")

JWT_ALGORITHM = "HS256"
ACCESS_TOKEN_EXPIRE_HOURS = 24

pwd_context = CryptContext(schemes=["bcrypt"], deprecated="auto")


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


def create_access_token(user_id: int, org_id: int, role: str, email: str) -> str:
    """Create a signed multi-tenant JWT access token (includes user_id, org_id, role)."""
    now = datetime.now(timezone.utc)
    payload = {
        "sub": str(user_id),
        "org_id": int(org_id),
        "role": role,
        "email": email,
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
    if "sub" not in payload or "org_id" not in payload:
        raise jwt.InvalidTokenError("Missing required claims")
    return payload
