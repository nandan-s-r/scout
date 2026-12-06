import re
from dataclasses import dataclass
from decimal import Decimal


@dataclass(frozen=True)
class Money:
    original: str
    currency: str
    scale: str
    instrument: str
    amount: Decimal


def normalise_inr(original: str, scale: str, instrument: str, currency: str = "INR") -> Money:
    """Accept exact decimal strings, optionally using Indian or western grouping."""
    if currency != "INR":
        raise ValueError("Only INR unit normalisation is supported")
    powers = {"rupee": 0, "lakh": 5, "crore": 7}
    if scale not in powers:
        raise ValueError("Unknown INR scale")
    if not isinstance(original, str) or not re.fullmatch(
        r"-?(?:[0-9]+|[0-9]{1,3}(?:,[0-9]{3})+|[0-9]{1,2}(?:,[0-9]{2})+,[0-9]{3})(?:\.[0-9]+)?", original
    ):
        raise ValueError("Expected a decimal string")
    sign, digits, exponent = Decimal(original.replace(",", "")).as_tuple()
    return Money(original, currency, scale, instrument, Decimal((sign, digits, exponent + powers[scale])))
