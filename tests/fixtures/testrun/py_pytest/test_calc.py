import os

import calc


def test_adds():
    assert calc.add(2, 3) == 5


def test_clamps():
    assert calc.clamp(9, 0, 5) == 5
    assert calc.clamp(-1, 0, 5) == 0


def test_no_key_in_the_environment():
    # the demo exports FAKE_API_KEY before it starts the runner
    assert "FAKE_API_KEY" not in os.environ
