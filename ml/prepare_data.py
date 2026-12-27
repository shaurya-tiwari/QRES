"""
prepare_data.py - Phase 2 Dataset Merge, Clean & Stratified Split
-----------------------------------------------------------------
What this file does:
- Reads raw Bitext support rows (`ml/data/raw.csv`), filters only clean unambiguous
  `intent` labels, and maps them to Qres's exact 5 departments.
- Strips Bitext template placeholders (`{{Person Name}}`) and `#12345` bill IDs while
  keeping real tech numbers intact (e.g. `500`, `502`, `503`, `504`, `2FA`).
- Merges Bitext with AI-generated SaaS rows (`ml/data/synthetic.csv`), removes blanks,
  duplicates, and cross-department conflicts, and balances all 5 departments to 450 each.
- Writes `clean.csv`, plus stratified leak-free `train.csv` (70%), `val.csv` (15%),
  and locked `test.csv` (15%) inside `ml/data/`.
"""

from pathlib import Path
import re #Regex — {{Person Name}} aur #85632 jaisi kachra cheezein clean karne ke liye.
import pandas as pd
from sklearn.model_selection import train_test_split # for split Data ko barabar % mein train / val / test todne ke liye (stratify support ke saath).

DATA_DIR = Path(__file__).resolve().parent / "data" #File chahe kisi bhi folder se run karo, ye hamesha ml/data/ ko sahi pakdega (hardcoded path bug nahi aayega).
RAW_PATH = DATA_DIR / "raw.csv"
SYNTHETIC_PATH = DATA_DIR / "synthetic.csv"
CLEAN_PATH = DATA_DIR / "clean.csv"
TRAIN_PATH = DATA_DIR / "train.csv"
VAL_PATH = DATA_DIR / "val.csv"
TEST_PATH = DATA_DIR / "test.csv"

DEPARTMENTS = ("UI", "Backend", "Payment", "Delivery", "Account")
TARGET_PER_DEPT = 450 #Har department mein barabar rows (taaki koi dept dominate na kare).
RANDOM_SEED = 42 #Shuffle har baar same ho — taaki result reproducible rahe


#columsn name = Bitext ke 27 intents mein se sirf 18 clean intents ko Qres ke exact DB names (Payment, Delivery, Account) se jodta hai. Baaki noisy intents (complaint, newsletter_subscription, contact_*,
INTENT_TO_DEPARTMENT = {
    "payment_issue": "Payment",
    "check_payment_methods": "Payment",
    "get_refund": "Payment",
    "track_refund": "Payment",
    "check_refund_policy": "Payment",
    "check_invoice": "Payment",
    "get_invoice": "Payment",
    "track_order": "Delivery",
    "delivery_period": "Delivery",
    "delivery_options": "Delivery",
    "change_shipping_address": "Delivery",
    "set_up_shipping_address": "Delivery",
    "recover_password": "Account",
    "registration_problems": "Account",
    "edit_account": "Account",
    "switch_account": "Account",
    "create_account": "Account",
    "delete_account": "Account",
}

# regex cleanup 
_TEMPLATE_PLACEHOLDER_RE = re.compile(r"\{\{[^}]*\}\}")
_HASH_ID_RE = re.compile(r"#\d+")
_MULTISPACE_RE = re.compile(r"\s+")


# What this function does:
# Removes template placeholders like {{Person Name}} and bill IDs like #85632,
# and collapses extra spaces into one space (keeps tech codes like 500, 503, 2FA safe).
def clean_complaint_text(raw_text: str) -> str:
    if not isinstance(raw_text, str):
        return ""
    cleaned = _TEMPLATE_PLACEHOLDER_RE.sub(" ", raw_text)
    cleaned = _HASH_ID_RE.sub(" ", cleaned)
    return _MULTISPACE_RE.sub(" ", cleaned).strip()


# What this function does:
# Turns text into lowercase with single spaces ONLY for comparing duplicates
# (so "OTP fail" and "  otp  fail " are recognized as the same sentence).
def normalize_key(text: str) -> str:
    return _MULTISPACE_RE.sub(" ", str(text).lower().strip())




# What this function does:
# Reads ml/data/synthetic.csv, checks required columns (text, department),
# drops blanks/invalid department names, cleans text, and tags each row as "synthetic".
def load_synthetic_rows() -> pd.DataFrame:
    df = pd.read_csv(SYNTHETIC_PATH)
    required_cols = {"text", "department"}
    if not required_cols.issubset(df.columns):
        raise ValueError(f"synthetic.csv must have columns {required_cols}, got {list(df.columns)}")

    df = df[["text", "department"]].dropna().copy()
    df["text"] = df["text"].map(clean_complaint_text)
    df["department"] = df["department"].astype(str).str.strip()
    df = df[(df["text"] != "") & (df["department"].isin(DEPARTMENTS))]
    df["source"] = "synthetic"
    return df


# What this function does:
# Reads ml/data/raw.csv (Bitext), keeps only clean mapped intents, cleans placeholders,
# and picks evenly across intents (round-robin) to top up each department to TARGET_PER_DEPT (450).
def load_bitext_topup(synthetic_counts: dict[str, int]) -> pd.DataFrame:
    raw_df = pd.read_csv(RAW_PATH)
    raw_df = raw_df[raw_df["intent"].isin(INTENT_TO_DEPARTMENT)].copy()
    raw_df["department"] = raw_df["intent"].map(INTENT_TO_DEPARTMENT)
    raw_df["text"] = raw_df["instruction"].map(clean_complaint_text)
    raw_df = raw_df[raw_df["text"] != ""]
    raw_df["norm_key"] = raw_df["text"].map(normalize_key)
    raw_df = raw_df.drop_duplicates(subset=["norm_key"]).copy()

    raw_df = raw_df.sample(frac=1.0, random_state=RANDOM_SEED)

    selected_parts = []
    for dept in DEPARTMENTS:
        needed = max(0, TARGET_PER_DEPT - synthetic_counts.get(dept, 0))
        if needed == 0:
            continue

        dept_df = raw_df[raw_df["department"] == dept]
        if dept_df.empty:
            continue

        dept_df = dept_df.copy()
        dept_df["intent_rank"] = dept_df.groupby("intent").cumcount()
        picked = dept_df.sort_values(["intent_rank", "intent"]).head(needed)
        selected_parts.append(picked[["text", "department"]].assign(source="bitext"))

    if not selected_parts:
        return pd.DataFrame(columns=["text", "department", "source"])
    return pd.concat(selected_parts, ignore_index=True)

# What this function does:
# Drops exact duplicate sentences AND drops confusing sentences that appear
# under two different departments so the model never gets mixed signals.
def remove_duplicates_and_conflicts(df: pd.DataFrame) -> pd.DataFrame:
    df = df.copy()                                                            # Original df safe rakho (no side-effects)
    df["norm_key"] = df["text"].map(normalize_key)                            # Lowercase + single-space compare key banao

    dept_counts_per_text = df.groupby("norm_key")["department"].nunique()     # Ek hi text kitne alag depts me hai?
    conflicting_keys = dept_counts_per_text[dept_counts_per_text > 1].index   # Jo >1 dept me hai = confusing label!
    if len(conflicting_keys) > 0:
        print(f"Dropped cross-department conflicts: {len(conflicting_keys)}")
        df = df[~df["norm_key"].isin(conflicting_keys)]                       # Confusing rows dono side se hata do

    before = len(df)
    df = df.sort_values("source", ascending=False).drop_duplicates(           # Duplicate hate to 'synthetic' row rakhna
        subset=["norm_key"], keep="first"
    )
    dropped = before - len(df)
    if dropped > 0:
        print(f"Dropped duplicate rows: {dropped}")

    return df.drop(columns=["norm_key"]).reset_index(drop=True)               # Temp column hatao + index 0..N reset


# What this function does:
# Splits clean data into train (70%), val (15%), and test (15%) with equal
# department ratios in each part, and asserts zero sentence overlap (no cheating/leakage).
def split_and_verify(clean_df: pd.DataFrame) -> tuple[pd.DataFrame, pd.DataFrame, pd.DataFrame]:
    train_df, temp_df = train_test_split(                                     # 70% train | 30% temp (val + test)
        clean_df,
        test_size=0.30,
        stratify=clean_df["department"],                                      # Har dept ka equal % rakho (no bias)
        random_state=RANDOM_SEED,                                             # Same split har baar reproducible
    )
    val_df, test_df = train_test_split(                                       # 30% ko aadha-aadha: 15% val | 15% test
        temp_df,
        test_size=0.50,
        stratify=temp_df["department"],                                       # Val & test me bhi equal dept %
        random_state=RANDOM_SEED,
    )

    train_keys = set(train_df["text"].map(normalize_key))                     # O(1) lookup set for overlap check
    val_keys = set(val_df["text"].map(normalize_key))
    test_keys = set(test_df["text"].map(normalize_key))

    assert train_keys.isdisjoint(val_keys), "Data leakage between train and val!"    # 0 overlap proof!
    assert train_keys.isdisjoint(test_keys), "Data leakage between train and test!"  # Sealed exam safe!
    assert val_keys.isdisjoint(test_keys), "Data leakage between val and test!"

    return (
        train_df.reset_index(drop=True),
        val_df.reset_index(drop=True),
        test_df.reset_index(drop=True),
    )

# What this function does:
# Runs the full data-prep pipeline end to end: loads synthetic + Bitext rows,
# merges & cleans them, splits into train/val/test, saves all 4 CSV files, and prints a summary.
def main() -> None:
    synthetic_df = load_synthetic_rows()                                       # AI wali synthetic.csv load
    synthetic_counts = synthetic_df["department"].value_counts().to_dict()     # Har dept me kitni rows hain
    print(f"Loaded synthetic rows: {len(synthetic_df)} -> {synthetic_counts}")

    bitext_df = load_bitext_topup(synthetic_counts)                            # Kami bharne ke liye Bitext se lo
    print(f"Sampled Bitext rows:   {len(bitext_df)} -> {bitext_df['department'].value_counts().to_dict()}")

    merged_df = pd.concat([synthetic_df, bitext_df], ignore_index=True)        # Dono tables upar-neeche jod do
    clean_df = remove_duplicates_and_conflicts(merged_df)                      # Duplicates + conflicts hatao
    clean_df = clean_df.sample(frac=1.0, random_state=RANDOM_SEED).reset_index(drop=True)  # Shuffle rows

    train_df, val_df, test_df = split_and_verify(clean_df)                     # 70 / 15 / 15 split + 0 leak check

    clean_df.to_csv(CLEAN_PATH, index=False)                                   # 4 nayi files disk pe save!
    train_df.to_csv(TRAIN_PATH, index=False)
    val_df.to_csv(VAL_PATH, index=False)
    test_df.to_csv(TEST_PATH, index=False)

    print("\n=== SAVED CLEAN & SPLIT DATASETS ===")
    print(f"clean.csv : {len(clean_df):4d} rows -> {clean_df['department'].value_counts().to_dict()}")
    print(f"train.csv : {len(train_df):4d} rows -> {train_df['department'].value_counts().to_dict()}")
    print(f"val.csv   : {len(val_df):4d} rows -> {val_df['department'].value_counts().to_dict()}")
    print(f"test.csv  : {len(test_df):4d} rows -> {test_df['department'].value_counts().to_dict()}  (LOCKED!)")
    print("\nSource breakdown in clean.csv:")
    print(pd.crosstab(clean_df["department"], clean_df["source"]).to_string())
    print("\nZero-leakage assertion PASSED!")


if __name__ == "__main__":
    main()