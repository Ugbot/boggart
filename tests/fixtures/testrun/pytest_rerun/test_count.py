import os


def _mark(name):
    with open(os.path.join(os.environ["TEST_UNDECLARED_OUTPUTS_DIR"], "attempts.txt"), "a") as f:
        f.write(name + "\n")


def test_one():
    _mark("test_one")


def test_two():
    _mark("test_two")
    assert False
