"""
manager.py - Manager / Admin Routes (/manager/*)
------------------------------------------------
What this file does:
- Holds endpoints that only a company Admin/Manager is allowed to run (protected by `require_admin`).
- Currently lets the Admin create new employees inside their own organization (`POST /manager/employees`) and auto-assigns any waiting unassigned tickets in that department.
"""

import logging                                                  # Log non-fatal routing warnings cleanly
from typing import Annotated                                    # Attach strip+length constraints to Pydantic fields
from fastapi import APIRouter, Depends, HTTPException, status   # APIRouter + role dependency + HTTP errors
from pydantic import BaseModel, StringConstraints               # Validate + trim new employee JSON body
from sqlalchemy import text                                     # Safe parameterized SQL
from sqlalchemy.exc import DBAPIError, IntegrityError           # Catch duplicate email / DB rule violations
from sqlalchemy.orm import Session                              # DB session type hint
from .auth import NewPasswordStr, NormalizedEmailStr, hash_password  # Shared validators + bcrypt hasher
from .db import (                                               # DB session, RLS, retry, safe error helpers
    get_db,
    raise_safe_db_http_error,
    run_with_db_retry,
    set_org_context,
)
from .deps import require_admin                                 # Blocks non-admins & sets org RLS context

logger = logging.getLogger(__name__)
router = APIRouter(prefix="/manager", tags=["Manager"])         # All routes here start with /manager


class EmployeeCreateRequest(BaseModel):                         # JSON body for POST /manager/employees
    name: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=100)]        # Trims & rejects blank "   " names (422)
    email: NormalizedEmailStr                                   # Globally unique lowercase login email
    post: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=100)] = "Support Engineer"  # Job title (no blank spaces)
    department: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=50)]   # e.g. UI, Backend, Payment, Delivery, Account
    password: NewPasswordStr                                    # Temporary password (8-72 chars & <=72 UTF-8 bytes)


@router.post("/employees", status_code=status.HTTP_201_CREATED)
def create_employee_account(
    employee_body: EmployeeCreateRequest,
    current_admin: dict = Depends(require_admin),               # Verifies admin JWT & activates RLS for admin's org
    db: Session = Depends(get_db),
):
    """Admin-only: create an employee inside the admin's org and route waiting tickets."""
    # Step 1: Look up department inside admin's org & release DB connection before ~150ms bcrypt
    def _find_department():
        set_org_context(db, current_admin["org_id"])            # Re-bind RLS on every retry (rollback clears SET LOCAL)
        row = db.execute(
            text("SELECT id, name FROM departments WHERE name = :department_name AND is_active"),
            {"department_name": employee_body.department},
        ).mappings().first()
        department_data = dict(row) if row else None            # Copy row before closing read transaction
        db.rollback()                                           # Return DB pool slot before CPU-heavy bcrypt
        return department_data

    try:
        target_department = run_with_db_retry(db, _find_department)
    except DBAPIError as db_error:
        raise_safe_db_http_error(db_error)                      # Map lock/timeout safely instead of 500 crash

    if not target_department:
        raise HTTPException(
            status_code=400,
            detail=f"Department '{employee_body.department}' not found",
        )

    # Step 2: Hash temp password with 0 DB connections held (~150ms CPU bcrypt)
    hashed_temp_password = hash_password(employee_body.password)

    # Step 3: Start a fresh RLS-scoped transaction & create employee atomically
    try:
        set_org_context(db, current_admin["org_id"])            # Required again because Step 1 released SET LOCAL
        created_employee_id = db.execute(
            text(
                "SELECT create_employee("
                "  :created_by_admin_id, :employee_name, :employee_email,"
                "  :password_hash, :job_post, :department_id"
                ")"
            ),
            {
                "created_by_admin_id": current_admin["id"],
                "employee_name": employee_body.name,
                "employee_email": employee_body.email,
                "password_hash": hashed_temp_password,
                "job_post": employee_body.post,
                "department_id": target_department["id"],
            },
        ).scalar()
        db.commit()                                             # Commit user creation before routing tickets
    except IntegrityError as integrity_error:
        db.rollback()
        if getattr(integrity_error.orig, "pgcode", None) == "23505":
            raise HTTPException(status_code=409, detail="Email already registered")
        raise_safe_db_http_error(integrity_error)               # Non-unique CHECK/FK failures map to safe 400 (never fake 409)
    except DBAPIError as db_error:
        db.rollback()
        raise_safe_db_http_error(db_error)                      # Map SQLSTATE safely (no raw schema leak)

    # Golden rule: run route_unassigned in a fresh retried transaction after commit
    def _route_waiting():
        set_org_context(db, current_admin["org_id"])
        count = db.execute(
            text("SELECT route_unassigned(:department_id)"),
            {"department_id": target_department["id"]},
        ).scalar()
        db.commit()
        return count

    try:
        assigned_waiting_tickets = run_with_db_retry(db, _route_waiting)
    except DBAPIError:
        # Employee is already committed; do not fail 201 if routing hits temporary contention
        logger.warning("route_unassigned skipped after lock retries for dept_id=%s", target_department["id"])
        assigned_waiting_tickets = 0

    return {
        "id": created_employee_id,
        "org_id": current_admin["org_id"],
        "name": employee_body.name,
        "email": employee_body.email,
        "post": employee_body.post,
        "department": target_department["name"],
        "routed_unassigned_tickets": assigned_waiting_tickets,
    }