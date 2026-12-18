import os                                 # Read environment variables
from dotenv import load_dotenv            # Load variables from .env file
from sqlalchemy import create_engine      # Create DB connection pool
from sqlalchemy.orm import sessionmaker   # Factory to open DB sessions

load_dotenv()  # Read .env into os.environ

# Get DB address from .env, or use local Docker Postgres as fallback
DATABASE_URL = os.getenv(
    "DATABASE_URL",
    "postgresql://qres:qres123@localhost:5432/qres_db",
)

# Tell SQLAlchemy to use the installed psycopg2 driver
if DATABASE_URL.startswith("postgresql://"):
    DATABASE_URL = DATABASE_URL.replace("postgresql://", "postgresql+psycopg2://", 1)

# Connection pool; pool_pre_ping checks if DB connection is alive before querying
engine = create_engine(DATABASE_URL, pool_pre_ping=True)

# Each call to SessionLocal() opens a fresh DB session (we control commit manually)
SessionLocal = sessionmaker(autocommit=False, autoflush=False, bind=engine)


def get_db():
    """Open a DB session for one API request and close it when done."""
    db = SessionLocal()   # Start session
    try:
        yield db          # Give session to the API route
    finally:
        db.close()        # Always close session, even if an error happens