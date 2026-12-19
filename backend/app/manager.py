"""
manager.py - Manager / Admin Routes (/manager/*)
------------------------------------------------
What this file does:
- Holds endpoints that only a company Admin/Manager is allowed to run (protected by `require_admin`).
- Currently lets the Admin create new employees inside their own organization (`POST /manager/employees`) and auto-assigns any waiting unassigned tickets in that department.
"""

from fastapi import APIRouter, Depends, HTTPException, status   # APIRouter + role dependency + HTTP errors
from pydantic import BaseModel, EmailStr, Field                 # Validate new employee JSON body
from sqlalchemy import text                                     # Safe parameterized SQL
from sqlalchemy.exc import DBAPIError, IntegrityError           # Catch duplicate email / DB rule violations
from sqlalchemy.orm import Session                              # DB session type hint
from .auth import hash_password                                 # Bcrypt password hasher from auth.py
from .db import get_db, set_org_context                         # DB session + RLS org_id setter
from .deps import require_admin                                 # Blocks non-admins & sets org RLS context

router = APIRouter(prefix="/manager", tags=["Manager"])         # All routes here start with /manager


class EmployeeCreateRequest(BaseModel):                         # JSON body for POST /manager/employees
    name: str = Field(min_length=1, max_length=100)             # Employee full name
    email: EmailStr                                             # Globally unique login email
    post: str = Field(default="Support Engineer", max_length=100)  # Job title (optional default)
    department: str = Field(min_length=1, max_length=50)        # e.g. UI, Backend, Payment, Delivery, Account
    password: str = Field(min_length=8, max_length=72)          # Temporary password (must_change_password=True)


@router.post("/employees", status_code=status.HTTP_201_CREATED)
def create_employee_account(
    employee_body: EmployeeCreateRequest,
    current_admin: dict = Depends(require_admin),               # Verifies admin JWT & activates RLS for admin's org
    db: Session = Depends(get_db),
):
    """Admin-only: create an employee inside the admin's org and route waiting tickets."""
    # Find department inside this admin's organization only (RLS is already active)
    target_department = db.execute(
        text("SELECT id, name FROM departments WHERE name = :department_name AND is_active"),
        {"department_name": employee_body.department},
    ).mappings().first()

    if not target_department:
        raise HTTPException(
            status_code=400,
            detail=f"Department '{employee_body.department}' not found",
        )

    # Create employee atomically via Postgres create_employee() function
    try:
        hashed_temp_password = hash_password(employee_body.password)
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
    except IntegrityError:
        db.rollback()
        raise HTTPException(status_code=409, detail="Email already registered")
    except DBAPIError as db_error:
        db.rollback()
        raise HTTPException(status_code=400, detail=str(db_error.orig))

    # Golden rule: run route_unassigned in a fresh transaction after commit (new set_org_context needed!)
    set_org_context(db, current_admin["org_id"])
    assigned_waiting_tickets = db.execute(
        text("SELECT route_unassigned(:department_id)"),
        {"department_id": target_department["id"]},
    ).scalar()
    db.commit()

    return {
        "id": created_employee_id,
        "org_id": current_admin["org_id"],
        "name": employee_body.name,
        "email": employee_body.email,
        "post": employee_body.post,
        "department": target_department["name"],
        "routed_unassigned_tickets": assigned_waiting_tickets,
    }