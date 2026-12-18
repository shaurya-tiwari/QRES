import os                                          # Read environment variables
from datetime import datetime, timedelta, timezone # Handle token expiry time
import jwt                                         # Create and read JWT tokens
from dotenv import load_dotenv                     # Load variables from .env
from passlib.context import CryptContext           # Hash and verify passwords

load_dotenv()  # Load .env into os.environ

JWT_SECRET = os.getenv("JWT_SECRET", "qres-dev-secret-change-in-prod")  # Signing key
JWT_ALGORITHM = "HS256"                                               # Standard JWT algorithm
ACCESS_TOKEN_EXPIRE_HOURS = 24                                        # Token stays valid for 24h

# Use bcrypt for secure password hashing
pwd_context = CryptContext(schemes=["bcrypt"], deprecated="auto")


def hash_password(password: str) -> str:
    """Turn plain password into a secure bcrypt hash."""
    return pwd_context.hash(password)


def verify_password(plain_password: str, password_hash: str) -> bool:
    """Check if entered password matches the saved hash."""
    return pwd_context.verify(plain_password, password_hash)


def create_access_token(user_id: int, role: str, email: str) -> str:
    """Create a signed JWT token containing user id, role, and expiry."""
    expire = datetime.now(timezone.utc) + timedelta(hours=ACCESS_TOKEN_EXPIRE_HOURS)
    payload = {
        "sub": str(user_id),  # Subject: who this token belongs to
        "role": role,         # Role: admin or employee
        "email": email,
        "exp": expire,        # Auto-expire timestamp
    }
    return jwt.encode(payload, JWT_SECRET, algorithm=JWT_ALGORITHM)


def decode_token(token: str) -> dict:
    """Verify JWT signature and return its payload."""
    return jwt.decode(token, JWT_SECRET, algorithms=[JWT_ALGORITHM])