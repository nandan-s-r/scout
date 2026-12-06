from calendar import monthrange
from datetime import date


def within_ten_years(incorporated: date, research_as_of: date) -> bool:
    """Calendar anniversary, including the last day of February for leap births."""
    year = incorporated.year + 10
    if year > date.max.year:
        return incorporated <= research_as_of
    day = min(incorporated.day, monthrange(year, incorporated.month)[1])
    return incorporated <= research_as_of <= incorporated.replace(year=year, day=day)
