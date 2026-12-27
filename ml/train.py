"""
train.py - Phase 2 Baseline NLP Model Trainer (TF-IDF + LogisticRegression)
---------------------------------------------------------------------------
What this file does:
- Loads the leak-free splits (`train.csv`, `val.csv`, `test.csv`) from `ml/data/`.
- Tunes `ngram_range` and `C` on `val.csv` only (keeps `test.csv` sealed until the end).
- Inspects top learned words, validation mistakes, confidence thresholds, and tricky human emails.
- Refits the winning pipeline on `train + val`, runs ONE final evaluation on `test.csv`,
  benchmarks single-email latency, and saves `model.pkl`, `metrics.json`, and `confusion_matrix.png`.
"""

import json                                                     # Final metrics.json save karne ke liye
import time                                                     # Speed (ms per email) naapne ke liye
from pathlib import Path                                        # Safe paths (kisi bhi folder se run ho)
import joblib                                                   # Trained model ko model.pkl me save
import matplotlib.pyplot as plt                                 # Confusion matrix chart save karne ke liye
import pandas as pd                                             # train/val/test CSV padhne ke liye
from sklearn.feature_extraction.text import ENGLISH_STOP_WORDS, TfidfVectorizer  # Text -> TF-IDF numbers + stopwords
from sklearn.linear_model import LogisticRegression             # Numbers -> 5 dept probabilities (LR)
from sklearn.metrics import (                                   # Scoring tools
    ConfusionMatrixDisplay,
    classification_report,
    confusion_matrix,
    f1_score,
)
from sklearn.pipeline import Pipeline                           # TF-IDF + LR ko 1 dabbe me band karta hai

ML_DIR = Path(__file__).resolve().parent                        # .../Q-RES/ml
DATA_DIR = ML_DIR / "data"                                      # Input CSVs
ARTIFACTS_DIR = ML_DIR / "artifacts"                            # Output model.pkl
REPORTS_DIR = ML_DIR / "reports"                                # Output metrics.json + png

TRAIN_PATH = DATA_DIR / "train.csv"
VAL_PATH = DATA_DIR / "val.csv"
TEST_PATH = DATA_DIR / "test.csv"
MODEL_PATH = ARTIFACTS_DIR / "model.pkl"
METRICS_PATH = REPORTS_DIR / "metrics.json"
CM_PATH = REPORTS_DIR / "confusion_matrix.png"

DEPARTMENTS = ["UI", "Backend", "Payment", "Delivery", "Account"]
RANDOM_SEED = 42

# Remove noisy filler words ("the", "on", "our") while keeping negation & timing clues
# ("not delivered", "no OTP", "still pending", "after login") so meaning never flips.
_KEEP_WORDS = {"not", "no", "nor", "never", "cannot", "nothing", "without", "nobody", "none", "after", "still"}
SAFE_STOP_WORDS = sorted(ENGLISH_STOP_WORDS - _KEEP_WORDS)


def build_pipeline(ngram_range: tuple[int, int] = (1, 2), c_value: float = 1.0) -> Pipeline:
    """
    Build the TF-IDF + LogisticRegression training/inference pipeline.

    Why: Bundling vectorizer and classifier guarantees live emails go through
    the exact same text-to-number transform used during training.
    """
    return Pipeline([
        (
            "tfidf",
            TfidfVectorizer(
                lowercase=True,           # "Refund" aur "refund" same maano
                stop_words=SAFE_STOP_WORDS,  # Drop "the/on/our" style bias, keep "not/no/still/after"
                ngram_range=ngram_range,  # (1,2) = single word + 2-word pair ("500 error", "money deducted")
                sublinear_tf=True,        # 1 word 10x aaye to uska score explode na ho
                min_df=2,                 # Sirf 1 email me aane wala rare noise word ignore
                max_features=10000,       # Top 10,000 clue words/pairs (fast + tiny .pkl)
            ),
        ),
        (
            "clf",
            LogisticRegression(
                alpha=1.0 / c_value,      # sklearn 1.10+ API (same math as C=c_value, zero FutureWarning)
                class_weight="balanced",  # Har dept ko barabar importance (fair Macro-F1)
                max_iter=1000,            # Seekhne ke liye sufficient iterations
                random_state=RANDOM_SEED,
            ),
        ),
    ])


def show_top_words(pipeline: Pipeline, top_n: int = 8) -> None:
    """
    Print the highest-weighted clue words/phrases learned for each department.

    Why: Quick sanity check that the classifier relies on real complaint signals
    (e.g. "refund", "500 error") rather than template junk or dataset artifacts.
    """
    vectorizer = pipeline.named_steps["tfidf"]
    classifier = pipeline.named_steps["clf"]
    feature_names = vectorizer.get_feature_names_out()

    print("\n=== TOP CLUE WORDS PER DEPARTMENT ===")
    for class_idx, dept in enumerate(classifier.classes_):
        top_indices = classifier.coef_[class_idx].argsort()[::-1][:top_n]
        top_words = ", ".join(feature_names[i] for i in top_indices)
        print(f"  {dept:10s}: {top_words}")


def inspect_validation(pipeline: Pipeline, X_val: pd.Series, y_val: pd.Series) -> None:
    """
    Evaluate a model on `val.csv` and print accuracy, Macro-F1, and misclassified rows.

    Why: Shows which departments get confused (e.g. UI vs Backend) so we can fix
    data or tuning issues before touching the sealed `test.csv` set.
    """
    val_preds = pipeline.predict(X_val)                         # Predicted department per email
    val_probs = pipeline.predict_proba(X_val).max(axis=1)       # Highest probability (confidence)
    accuracy = float((val_preds == y_val).mean())
    macro_f1 = float(f1_score(y_val, val_preds, labels=DEPARTMENTS, average="macro"))

    print(f"\n=== VALIDATION REPORT (Accuracy: {accuracy:.3f} | Macro-F1: {macro_f1:.3f}) ===")
    print(classification_report(y_val, val_preds, labels=DEPARTMENTS, digits=3))

    wrong_mask = val_preds != y_val
    wrong_df = pd.DataFrame({
        "true": y_val[wrong_mask].values,
        "pred": val_preds[wrong_mask],
        "conf": val_probs[wrong_mask].round(2),
        "text": X_val[wrong_mask].values,
    })
    print(f"Wrong validation predictions: {len(wrong_df)} / {len(y_val)}")
    if not wrong_df.empty:
        print(wrong_df.head(10).to_string(index=False))


def pick_best_config(
    X_train: pd.Series, y_train: pd.Series, X_val: pd.Series, y_val: pd.Series
) -> tuple[tuple[int, int], float, float, Pipeline]:
    """
    Grid-search a small set of `(ngram_range, C)` candidates using `val.csv` Macro-F1.

    Why: Picks the best generalization hyperparameters cleanly without leaking
    any information from `test.csv`.
    Returns: `(best_ngram, best_c, best_val_macro_f1, best_fitted_pipeline)`.
    """
    print("\n=== TUNING ON VAL.CSV (TEST.CSV REMAINS LOCKED!) ===")
    best_score = -1.0
    best_ngram = (1, 2)
    best_c = 1.0
    best_model = None

    for ngram_range in ((1, 1), (1, 2)):
        for c_value in (0.5, 1.0, 2.0, 5.0):
            candidate = build_pipeline(ngram_range=ngram_range, c_value=c_value)
            candidate.fit(X_train, y_train)                     # Seekho ONLY from train.csv
            train_preds = candidate.predict(X_train)            # Overfitting check: train vs val gap
            val_preds = candidate.predict(X_val)                # Mock test on val.csv
            train_score = float(f1_score(y_train, train_preds, labels=DEPARTMENTS, average="macro"))
            score = float(f1_score(y_val, val_preds, labels=DEPARTMENTS, average="macro"))
            gap = train_score - score
            print(
                f"  ngram={ngram_range}  C={c_value:<3}  alpha={1.0/c_value:<4.2f}"
                f"  ->  train={train_score:.4f} | val={score:.4f} | gap={gap:+.4f}"
            )
            if score > best_score:
                best_score = score
                best_ngram = ngram_range
                best_c = c_value
                best_model = candidate

    print(f"Best config: ngram={best_ngram}, C={best_c} (val Macro-F1={best_score:.4f})")
    return best_ngram, best_c, best_score, best_model


def pick_review_threshold(pipeline: Pipeline, X_val: pd.Series, y_val: pd.Series) -> float:
    """
    Sweep confidence thresholds on `val.csv` and select a balanced `needs_review` cutoff.

    Why: Ensures only ~5-10% genuinely uncertain emails get flagged for manual
    manager review, preventing alert fatigue while protecting auto-routed accuracy.
    """
    val_preds = pipeline.predict(X_val)
    val_probs = pipeline.predict_proba(X_val).max(axis=1)
    chosen = 0.40

    print("\n=== CONFIDENCE THRESHOLD CHECK (VAL.CSV) ===")
    for th in (0.40, 0.45, 0.50, 0.55, 0.60):
        flagged_mask = val_probs < th
        flagged_pct = float(flagged_mask.mean()) * 100.0
        confident_acc = float((val_preds[~flagged_mask] == y_val[~flagged_mask]).mean()) if (~flagged_mask).any() else 0.0
        print(f"  threshold={th:.2f}  ->  flagged={flagged_pct:5.1f}%  |  confident_acc={confident_acc:.3f}")
        if flagged_pct <= 10.0:
            chosen = th

    print(f"Selected review_threshold: {chosen:.2f}")
    return chosen


def stress_test_samples(pipeline: Pipeline, threshold: float) -> None:
    """
    Run hand-picked tricky/mixed human complaints through the fitted pipeline.

    Why: Verifies behavior on cross-department sentences (e.g. login button + 500 error)
    and vague messages that clean synthetic splits may under-represent.
    """
    samples = [
        ("Delivery", "my order is not delivered"),
        ("UI", "checkout button overlaps text on mobile"),
        ("Backend", "getting 500 internal server error on API"),
        ("Payment", "money deducted twice but order failed"),
        ("Account", "OTP not coming and account is locked"),
        ("UI", "payment went through fine but the submit button froze"),
        ("Backend", "after clicking login button dashboard throws 500 error"),
        ("Unclear", "hi please help me with something"),
    ]
    classes = list(pipeline.classes_)

    print("\n=== TRICKY HUMAN EMAIL STRESS TEST ===")
    for expected, text in samples:
        probs = pipeline.predict_proba([text])[0]
        best_idx = int(probs.argmax())
        pred_dept = classes[best_idx]
        conf = float(probs[best_idx])
        flag = "REVIEW" if conf < threshold else "AUTO"
        print(f"  [{flag:6s}] exp={expected:8s} pred={pred_dept:8s} conf={conf:.2f} | {text}")


def save_final_artifacts(
    model: Pipeline,
    X_test: pd.Series,
    y_test: pd.Series,
    best_ngram: tuple[int, int],
    best_c: float,
    val_macro_f1: float,
    threshold: float,
    train_rows: int,
    val_rows: int,
) -> None:
    """
    Run the ONE-TIME final evaluation on sealed `test.csv` and export Phase 2 artifacts.

    Saves:
    - `ml/artifacts/model.pkl`: bundled TF-IDF + LogisticRegression pipeline.
    - `ml/reports/metrics.json`: Macro-F1, per-class F1, threshold, latency, and model size.
    - `ml/reports/confusion_matrix.png`: visual breakdown of predictions vs true labels.
    """
    ARTIFACTS_DIR.mkdir(parents=True, exist_ok=True)
    REPORTS_DIR.mkdir(parents=True, exist_ok=True)

    test_preds = model.predict(X_test)                          # SEALED EXAM: sirf 1 baar!
    test_accuracy = float((test_preds == y_test).mean())
    test_macro_f1 = float(f1_score(y_test, test_preds, labels=DEPARTMENTS, average="macro"))
    per_class = classification_report(
        y_test, test_preds, labels=DEPARTMENTS, output_dict=True
    )

    print(f"\n=== FINAL 1-TIME TEST.CSV RESULT ===")
    print(f"Accuracy : {test_accuracy:.4f}")
    print(f"Macro-F1 : {test_macro_f1:.4f}")
    print(classification_report(y_test, test_preds, labels=DEPARTMENTS, digits=3))

    # Measure average prediction latency over 100 single-email calls (after 1 warmup)
    sample_text = "my order is not delivered yet please check tracking"
    model.predict_proba([sample_text])
    start = time.perf_counter()
    for _ in range(100):
        model.predict_proba([sample_text])
    avg_latency_ms = (time.perf_counter() - start) * 1000.0 / 100.0
    print(f"Avg inference latency: {avg_latency_ms:.2f} ms/email")

    # Save confusion matrix PNG
    cm = confusion_matrix(y_test, test_preds, labels=DEPARTMENTS)
    disp = ConfusionMatrixDisplay(confusion_matrix=cm, display_labels=DEPARTMENTS)
    disp.plot(cmap="Blues", xticks_rotation=25)
    plt.title(f"Qres Baseline Confusion Matrix (test Macro-F1={test_macro_f1:.3f})")
    plt.tight_layout()
    plt.savefig(CM_PATH, dpi=150)
    plt.close()

    # Save trained pipeline (TF-IDF + LogReg bundled together)
    joblib.dump(model, MODEL_PATH)

    # Save metrics proof JSON
    metrics = {
        "model": "TfidfVectorizer + LogisticRegression",
        "departments": DEPARTMENTS,
        "dataset_sizes": {"train": train_rows, "val": val_rows, "test": len(X_test)},
        "final_fit_on": "train+val",
        "best_params": {"ngram_range": list(best_ngram), "C": best_c},
        "review_threshold": threshold,
        "val_macro_f1": round(val_macro_f1, 4),
        "test_accuracy": round(test_accuracy, 4),
        "test_macro_f1": round(test_macro_f1, 4),
        "per_class_f1": {dept: round(per_class[dept]["f1-score"], 4) for dept in DEPARTMENTS},
        "avg_latency_ms": round(avg_latency_ms, 3),
        "model_size_kb": round(MODEL_PATH.stat().st_size / 1024.0, 1),
    }
    METRICS_PATH.write_text(json.dumps(metrics, indent=2), encoding="utf-8")

    print(f"\nSaved model   -> {MODEL_PATH} ({metrics['model_size_kb']} KB)")
    print(f"Saved metrics -> {METRICS_PATH}")
    print(f"Saved chart   -> {CM_PATH}")


def main() -> None:
    """
    Orchestrate the full Phase 2 training workflow end to end.

    Steps: load X/y splits -> tune on val -> inspect words/errors/threshold ->
    stress-test tricky emails -> refit winner on train+val -> evaluate ONCE on test.csv.
    """
    train_df = pd.read_csv(TRAIN_PATH)
    val_df = pd.read_csv(VAL_PATH)
    test_df = pd.read_csv(TEST_PATH)

    # X = input complaint text | y = correct department label
    X_train, y_train = train_df["text"].astype(str), train_df["department"].astype(str)
    X_val, y_val = val_df["text"].astype(str), val_df["department"].astype(str)
    X_test, y_test = test_df["text"].astype(str), test_df["department"].astype(str)

    # Step 1: Tune ONLY on train -> val
    best_ngram, best_c, val_macro_f1, best_val_model = pick_best_config(X_train, y_train, X_val, y_val)

    # Step 2: Inspect learned clue words, val errors, and pick data-driven confidence threshold
    show_top_words(best_val_model)
    inspect_validation(best_val_model, X_val, y_val)
    threshold = pick_review_threshold(best_val_model, X_val, y_val)

    # Step 3: Stress-test tricky mixed human emails
    stress_test_samples(best_val_model, threshold)

    # Step 4: Refit locked best config on train+val for maximum signal before final 1-time test
    X_trainval = pd.concat([X_train, X_val], ignore_index=True)
    y_trainval = pd.concat([y_train, y_val], ignore_index=True)
    final_model = build_pipeline(ngram_range=best_ngram, c_value=best_c)
    final_model.fit(X_trainval, y_trainval)

    # Step 5: Final ONE-TIME exam on locked test.csv + export artifacts
    save_final_artifacts(
        final_model,
        X_test,
        y_test,
        best_ngram,
        best_c,
        val_macro_f1,
        threshold,
        len(X_train),
        len(X_val),
    )


if __name__ == "__main__":
    main()