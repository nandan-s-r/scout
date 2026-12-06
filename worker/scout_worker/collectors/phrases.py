"""Phrase keys for planning. Keep word order and symbols that change a technical term."""

import re
import unicodedata

# Common sector spellings in Indian award and incubator directories.
TECH_SECTOR = re.compile(r"\b(deep|health|fin|agri|clean|climate|bio|med|food)[\s‐‑–-]*tech(?:nology)?\b")


def phrase_key(value: str) -> str:
    folded = unicodedata.normalize("NFKC", value).casefold()
    folded = TECH_SECTOR.sub(r"\1tech", folded)
    # Preserve symbols in technical names. Unicode dashes and ordinary hyphens are word separators.
    tokens = re.findall(r"[^\W_]+(?:\+\+|#)?", folded)
    return " ".join(tokens)


def phrase_matches(values, phrases) -> set[str]:
    # Match within an individual field. A company name followed by a sector must not create a phrase.
    fields = [" " + phrase_key(value) + " " for value in values]
    return {
        key
        for phrase in phrases
        if (key := phrase_key(phrase)) and any(" " + key + " " in field for field in fields)
    }
