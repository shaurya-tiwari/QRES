"""
predict.py - Live Email Department Predictor (Phase 2)
------------------------------------------------------
What this file does (simple words):
- Loads the trained brain (`model.pkl`) ONLY ONCE into memory so every email is super fast (<1ms).
- Reads our best confidence cutoff (`0.40`) from `metrics.json` (uses `0.40` if file is missing).
- Gives `predict(text)` -> `(department, confidence)`.
- Gives `predict_with_review(text, ...)` -> `(department, confidence, needs_review)` with 3 safety checks:
  1) Only pick from the company's ACTIVE departments (`allowed_departments`).
  2) If the model's top choice is turned OFF for that company -> mark for review.
  3) If the email has fewer than 2 known words (too vague) -> mark for review.
"""

from collections.abc import Iterable
from functools import lru_cache
import json
from pathlib import Path
import joblib

ML_DIR = Path(__file__).resolve().parent         # Points to Q-RES/ml folder from anywhere
MODEL_PATH = ML_DIR / "artifacts" / "model.pkl"  # Saved TF-IDF + LogReg brain
METRICS_PATH = ML_DIR / "reports" / "metrics.json"  # Saved test score & cutoff threshold
DEFAULT_REVIEW_THRESHOLD = 0.40                  # Backup cutoff if metrics.json is not deployed
MIN_KNOWN_TOKENS_FOR_AUTO = 2                    # Need at least 2 known words before auto-routing


# What this does: Opens model.pkl from disk ONLY once and remembers it in RAM (fast!).
@lru_cache(maxsize=1)
def _load_model():
    """Load the bundled TF-IDF + LogisticRegression pipeline once per process."""
    if not MODEL_PATH.exists():
        raise FileNotFoundError(
            f"Trained model not found at {MODEL_PATH}. Run `python ml/train.py` first."
        )
    return joblib.load(MODEL_PATH)


# What this does: Reads the tuned review cutoff (0.40) from metrics.json; falls back to 0.40 on error.
@lru_cache(maxsize=1)
def _load_default_threshold() -> float:
    """Read tuned review_threshold from metrics.json if shipped, else safe fallback."""
    if METRICS_PATH.exists():
        try:
            data = json.loads(METRICS_PATH.read_text(encoding="utf-8"))
            value = data.get("review_threshold")
            if isinstance(value, (int, float)) and 0.0 <= float(value) <= 1.0:
                return float(value)
        except (OSError, json.JSONDecodeError):
            pass
    return DEFAULT_REVIEW_THRESHOLD


# What this does: Counts how many words in the email our model actually knows (ignores unknown words).
def _count_known_tokens(model, cleaned_text: str) -> int:
    """Count distinct TF-IDF vocabulary features present in `cleaned_text`."""
    vectorizer = model.named_steps["tfidf"]
    return int(vectorizer.transform([cleaned_text]).nnz)


# What this does: Turns model probabilities into clean (department, score) pairs, e.g. ("Delivery", 0.70).
def _score_classes(model, cleaned_text: str) -> list[tuple[str, float]]:
    """Return `(department, probability)` pairs aligned with `model.classes_`."""
    probs = model.predict_proba([cleaned_text])[0]
    return [(str(dept), float(prob)) for dept, prob in zip(model.classes_, probs)]


# What this does: Simple prediction helper — returns only (best_department, confidence).
def predict(text: str) -> tuple[str, float]:
    """Predict `(department, confidence)` for a complaint email string."""
    cleaned = text.strip() if isinstance(text, str) else ""
    if not cleaned:
        raise ValueError("Input text cannot be empty")

    model = _load_model()
    dept, conf = max(_score_classes(model, cleaned), key=lambda pair: pair[1])
    return dept, round(conf, 4)


# What this does: Full safe predictor for production — picks best ACTIVE department for the company
# and returns needs_review=True when confidence is low, text is too vague (<2 known words),
# or the model's real top department is disabled for that company.
def predict_with_review(
    text: str,
    threshold: float | None = None,
    allowed_departments: Iterable[str] | None = None,
) -> tuple[str, float, bool]:
    cleaned = text.strip() if isinstance(text, str) else ""
    if not cleaned:
        raise ValueError("Input text cannot be empty")

    model = _load_model()
    active_threshold = _load_default_threshold() if threshold is None else float(threshold)
    all_scores = _score_classes(model, cleaned)
    raw_top_dept, raw_top_conf = max(all_scores, key=lambda pair: pair[1])  # Model's real #1 guess

    if allowed_departments is None:
        candidate_scores = all_scores
    else:
        # Keep only departments that are turned ON for this company
        allowed_lower = {dept.strip().lower() for dept in allowed_departments if dept and dept.strip()}
        candidate_scores = [(dept, prob) for dept, prob in all_scores if dept.lower() in allowed_lower]
        if not candidate_scores:
            raise ValueError("No allowed departments match the trained model labels")

    chosen_dept, chosen_conf = max(candidate_scores, key=lambda pair: pair[1])  # Best ACTIVE dept
    known_tokens = _count_known_tokens(model, cleaned)                          # Known-word count

    # True if model's real #1 guess is OFF for this company and model was sure about it
    inactive_top_conflict = (chosen_dept != raw_top_dept) and (raw_top_conf >= active_threshold)
    needs_review = (
        chosen_conf < active_threshold               # Model is unsure
        or known_tokens < MIN_KNOWN_TOKENS_FOR_AUTO  # Email has <2 known words (too vague)
        or inactive_top_conflict                     # Top matching department is disabled
    )
    return chosen_dept, round(chosen_conf, 4), needs_review
