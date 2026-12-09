"""Tests for the compiled reader and writer, and the pure-Python fallback."""
from random import Random

import pytest
from attrs import define, field, make_class
from hypothesis import given
from hypothesis.strategies import one_of

from flattrs import Uint8, Uint8Enum, converters, dumps, loads
from flattrs.converters import Builder, Converter

from .flattrs.models.common import Common1, Common2
from .flattrs.test_common import all_scalars, all_scalars_with_defaults, common1s
from .flattrs.test_enums import all_enums
from .flattrs.test_tableswithtables import contains_tables, optional_tables
from .flattrs.test_unions import (
    numbered_union_tables,
    unions_of_nested_tables,
    unions_of_optional_tables,
)
from .flattrs.test_vectors import (
    bytearray_tables,
    optional_vectors_of_scalars,
    vectors_of_common1s,
    vectors_of_optional_common1s,
    vectors_of_scalars,
)

compiled = pytest.mark.skipif(
    converters._reader is None or converters._writer is None,
    reason="needs the compiled extension",
)

#: What a malformed payload may raise. Anything else is a bug, and a crash
#: takes the test run down with it.
MALFORMED = (ValueError, KeyError)


@pytest.fixture
def fallback(monkeypatch: pytest.MonkeyPatch) -> Converter:
    """A converter using the generated-Python code paths."""
    monkeypatch.setattr(converters, "_reader", None)
    monkeypatch.setattr(converters, "_writer", None)
    return Converter()


@compiled
@given(
    one_of(
        common1s,
        all_scalars(),
        all_scalars_with_defaults(),
        all_enums,
        contains_tables,
        optional_tables,
        unions_of_nested_tables,
        unions_of_optional_tables,
        numbered_union_tables,
        vectors_of_scalars(),
        optional_vectors_of_scalars(),
        vectors_of_common1s(),
        vectors_of_optional_common1s(),
        bytearray_tables,
    )
)
def test_fallback_agrees(inst) -> None:
    """Both implementations write the same bytes and read the same objects."""
    old_reader, old_writer = converters._reader, converters._writer
    converters._reader = converters._writer = None
    try:
        fallback = Converter()
        fallback_payload = fallback.dumps(inst)
        fallback_loaded = fallback.loads(fallback_payload, inst.__class__)
    finally:
        converters._reader, converters._writer = old_reader, old_writer

    payload = dumps(inst)
    assert payload == bytes(fallback_payload)
    assert loads(payload, inst.__class__) == fallback_loaded == inst


def test_fallback_roundtrip(fallback: Converter) -> None:
    """The fallback works on its own."""
    inst = Common2(["a", "b", "a"], "c")
    assert fallback.loads(fallback.dumps(inst), Common2) == inst


@pytest.mark.parametrize("wrap", [bytearray, memoryview])
def test_loads_buffers(wrap) -> None:
    """Loading accepts any bytes-like object."""
    inst = Common1("id", 1, 2)
    assert loads(wrap(dumps(inst)), Common1) == inst


@compiled
def test_truncated() -> None:
    """Every truncation of a payload is rejected or loaded, never a crash."""
    payload = dumps(Common2(["a", "bc", "ünï"], "tail"))
    for end in range(len(payload)):
        try:
            loads(payload[:end], Common2)
        except MALFORMED:
            pass
    with pytest.raises(ValueError):
        loads(b"", Common2)


@compiled
def test_corrupted() -> None:
    """Corrupted payloads are rejected or loaded, never a crash."""

    @define
    class Inner:
        name: str
        numbers: list[Uint8]
        blob: bytes | None = None

    @define
    class Outer:
        inners: list[Inner]
        one: Inner | None
        either: Inner | Common1 | None
        strings: list[str]

    inner = Inner("inner", [1, 2, 3], b"blob")
    payload = dumps(Outer([inner, Inner("x", [])], inner, Common1("c", 1, 2), ["s"]))
    rng = Random(0)
    for _ in range(20_000):
        mutated = bytearray(payload)
        if rng.random() < 0.5:
            for _ in range(rng.randint(1, 3)):
                mutated[rng.randrange(len(mutated))] = rng.randrange(256)
        else:
            at = rng.randrange(len(mutated) - 3)
            mutated[at : at + 4] = rng.choice(
                [b"\xff\xff\xff\xff", b"\xff\xff\xff\x7f", b"\x00\x00\x00\x80"]
            )
        try:
            loads(bytes(mutated), Outer)
        except MALFORMED:
            pass


@compiled
def test_bad_root_offset() -> None:
    """An offset past the end of the payload is an error."""
    payload = dumps(Common1("id", 1, 2))
    with pytest.raises(ValueError, match="out of bounds"):
        loads(b"\xff\xff\xff\x7f" + payload[4:], Common1)


@define
class _Sparse:
    """Writes the same slots as `_Strict`, but may leave them all out."""

    string: str | None = None
    table: Common1 | None = None
    strings: list[str] | None = None
    tables: list[Common1] | None = None
    numbers: list[Uint8] | None = None


@compiled
def test_missing_required() -> None:
    """Required strings and tables must be present; required lists may not be."""

    @define
    class StrictString:
        string: str

    @define
    class StrictTable:
        string: str | None
        table: Common1

    @define
    class StrictLists:
        string: str | None
        table: Common1 | None
        strings: list[str]
        tables: list[Common1]
        numbers: list[Uint8]

    payload = dumps(_Sparse())

    with pytest.raises(ValueError, match="StrictString.string is missing"):
        loads(payload, StrictString)
    with pytest.raises(ValueError, match="StrictTable.table is missing"):
        loads(payload, StrictTable)
    assert loads(payload, StrictLists) == StrictLists(None, None, [], [], [])


def test_unknown_enum_and_union() -> None:
    """Values this side does not know are errors."""

    class Wide(Uint8Enum):
        A = 0
        B = 1

    class Narrow(Uint8Enum):
        A = 0

    @define
    class HasWide:
        e: Wide

    @define
    class HasNarrow:
        e: Narrow

    with pytest.raises(ValueError):
        loads(dumps(HasWide(Wide.B)), HasNarrow)

    @define
    class Other:
        x: Uint8 = 0

    @define
    class WideUnion:
        u: Common1 | Common2 | Other

    @define
    class NarrowUnion:
        u: Common1 | Common2

    with pytest.raises(KeyError):
        loads(dumps(WideUnion(Other())), NarrowUnion)


def test_shared_objects() -> None:
    """The same object may appear in several places."""

    @define
    class Shared:
        a: Common1
        b: Common1
        both: list[Common1]
        blob_a: bytes
        blob_b: bytes
        either: Common1 | Common2

    one = Common1("id", 1, 2)
    blob = b"blob"
    inst = Shared(one, one, [one, one], blob, blob, one)
    assert loads(dumps(inst), Shared) == inst


def test_wide_table() -> None:
    """Tables with many fields work."""
    Wide = make_class(
        "Wide", {f"f{i}": field(type=str if i % 2 else Uint8) for i in range(120)}
    )
    inst = Wide(*[str(i) if i % 2 else i for i in range(120)])
    assert loads(dumps(inst), Wide) == inst


def test_many_layouts() -> None:
    """Tables of one class with many different sets of present fields."""

    @define
    class Flags:
        a: str | None = None
        b: str | None = None
        c: str | None = None
        d: str | None = None
        e: str | None = None
        f: str | None = None
        g: str | None = None
        h: str | None = None
        i: str | None = None
        j: str | None = None

    @define
    class Holder:
        flags: list[Flags]

    inst = Holder(
        [
            Flags(*[("x" if n & (1 << bit) else None) for bit in range(10)])
            for n in range(1024)
        ]
    )
    assert loads(dumps(inst), Holder) == inst


def test_provided_builder() -> None:
    """A builder can be passed in, and grows as needed."""
    inst = Common2(["a" * 100, "b" * 1000], "c")
    assert dumps(inst, Builder(1)) == dumps(inst)


@compiled
def test_wrong_types() -> None:
    """Values of the wrong type are errors, not corrupt payloads."""
    with pytest.raises(TypeError):
        dumps(Common1(None, 1, 2))  # type: ignore[arg-type]
    with pytest.raises(TypeError):
        dumps(Common1(1, 1, 2))  # type: ignore[arg-type]
    with pytest.raises(OverflowError):
        dumps(Common1("id", 256, 2))
    with pytest.raises(TypeError):
        dumps(Common2(["a", None]))  # type: ignore[list-item]
