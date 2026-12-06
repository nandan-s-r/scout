import json
from pathlib import Path

import pytest
from pydantic import ValidationError
from scout_worker.contracts import ADAPTERS

FIXTURES = Path(__file__).resolve().parents[2] / "packages/contracts/fixtures"


@pytest.mark.parametrize("path", sorted(FIXTURES.glob("*/*.json")), ids=lambda p: p.stem)
def test_shared_fixture(path):
    fixture = json.loads(path.read_text())
    adapter = ADAPTERS[fixture["schema"]]
    if path.parent.name == "invalid":
        with pytest.raises(ValidationError):
            adapter.validate_python(fixture["data"])
    else:
        model = adapter.validate_python(fixture["data"])
        assert model.model_dump(exclude_unset=True) == fixture["data"]
