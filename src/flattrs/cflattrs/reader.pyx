# cython: language_level=3, boundscheck=False, wraparound=False, cdivision=True
"""A compiled Flatbuffer reader, driven by a per-class plan.

Every read is bounds-checked: payloads come from untrusted clients.
"""
from cpython.bytes cimport PyBytes_AS_STRING, PyBytes_GET_SIZE, PyBytes_FromStringAndSize
from cpython.unicode cimport PyUnicode_DecodeUTF8
from cpython.tuple cimport PyTuple_New, PyTuple_SET_ITEM
from cpython.list cimport PyList_New, PyList_SET_ITEM
from cpython.dict cimport PyDict_GetItem
from cpython.ref cimport Py_INCREF, PyObject
from cpython.long cimport PyLong_FromLongLong, PyLong_FromUnsignedLongLong, PyLong_FromLong
from cpython.float cimport PyFloat_FromDouble
from libc.string cimport memcpy
from libc.stdint cimport uint8_t, uint16_t, uint32_t, uint64_t, int8_t, int16_t, int32_t, int64_t

cpdef enum:
    K_SCALAR = 0
    K_ENUM = 1
    K_STRING = 2
    K_BYTES = 3
    K_TABLE = 4
    K_LIST_TABLES = 5
    K_LIST_STRINGS = 6
    K_LIST_SCALARS = 7
    K_LIST_ENUMS = 8
    K_UNION = 9

include "scalars.pxi"


cdef class Field:
    cdef str name
    cdef int kind
    cdef int64_t voff
    cdef int stype
    cdef bint optional
    cdef object default
    cdef object aux
    cdef object pytype

    def __init__(self, str name, int kind, int slot, int stype=0, bint optional=False, default=None, aux=None, pytype=None):
        self.name = name
        self.kind = kind
        self.voff = 4 + slot * 2
        self.stype = stype
        self.optional = optional
        self.default = default
        self.aux = aux
        self.pytype = pytype


cdef class TablePlan:
    cdef object cls
    cdef list fields
    cdef Py_ssize_t n

    def __init__(self, cls, list fields):
        self.cls = cls
        self.fields = fields
        self.n = len(fields)

    def loads(self, data):
        """Load an instance of the planned class from a bytes-like payload."""
        # The payload is copied unless it is `bytes`, so it cannot change
        # or be released while it is being read.
        cdef bytes payload = data if type(data) is bytes else bytes(data)
        cdef const unsigned char* b = <const unsigned char*>PyBytes_AS_STRING(payload)
        cdef Py_ssize_t n = PyBytes_GET_SIZE(payload)
        if n < 4:
            oob()
        return read_table(self, b, n, u32(b, 0))


cdef int oob() except -1:
    raise ValueError("flattrs: malformed buffer (read out of bounds)")


cdef inline uint16_t u16(const unsigned char* b, int64_t p) noexcept nogil:
    return <uint16_t>b[p] | (<uint16_t>b[p + 1] << 8)


cdef inline uint32_t u32(const unsigned char* b, int64_t p) noexcept nogil:
    return (<uint32_t>b[p] | (<uint32_t>b[p + 1] << 8) | (<uint32_t>b[p + 2] << 16)
            | (<uint32_t>b[p + 3] << 24))


cdef inline uint64_t u64(const unsigned char* b, int64_t p) noexcept nogil:
    return <uint64_t>u32(b, p) | (<uint64_t>u32(b, p + 4) << 32)


cdef inline object scalar(const unsigned char* b, int64_t p, int stype):
    """Read a scalar. The caller has checked the bounds."""
    cdef uint32_t i4
    cdef uint64_t i8
    cdef float f4
    cdef double f8
    if stype == S_I32:
        return PyLong_FromLong(<int32_t>u32(b, p))
    elif stype == S_BOOL:
        return b[p] != 0
    elif stype == S_U8:
        return PyLong_FromLong(b[p])
    elif stype == S_U16:
        return PyLong_FromLong(u16(b, p))
    elif stype == S_U32:
        return PyLong_FromUnsignedLongLong(u32(b, p))
    elif stype == S_U64:
        return PyLong_FromUnsignedLongLong(u64(b, p))
    elif stype == S_I8:
        return PyLong_FromLong(<int8_t>b[p])
    elif stype == S_I16:
        return PyLong_FromLong(<int16_t>u16(b, p))
    elif stype == S_I64:
        return PyLong_FromLongLong(<int64_t>u64(b, p))
    elif stype == S_F32:
        i4 = u32(b, p)
        memcpy(&f4, &i4, 4)
        return PyFloat_FromDouble(f4)
    else:
        i8 = u64(b, p)
        memcpy(&f8, &i8, 8)
        return PyFloat_FromDouble(f8)


cdef inline object to_enum(Field f, object raw):
    cdef PyObject* hit = PyDict_GetItem(f.aux, raw)
    if hit is not NULL:
        return <object>hit
    return f.pytype(raw)


cdef inline int64_t indirect(const unsigned char* b, int64_t n, int64_t p) except -1:
    """Follow the uoffset at p."""
    if p + 4 > n:
        oob()
    p += u32(b, p)
    if p + 4 > n:
        oob()
    return p


cdef object read_str(const unsigned char* b, int64_t n, int64_t p, bint decode):
    cdef int64_t l
    p = indirect(b, n, p)
    l = u32(b, p)
    if p + 4 + l > n:
        oob()
    if decode:
        return PyUnicode_DecodeUTF8(<const char*>b + p + 4, <Py_ssize_t>l, NULL)
    return PyBytes_FromStringAndSize(<const char*>b + p + 4, <Py_ssize_t>l)


cdef object read_table(TablePlan plan, const unsigned char* b, int64_t n, int64_t pos):
    cdef int64_t vt, vt_len, p, o, count, start, w
    cdef Py_ssize_t i, j, nf = plan.n
    cdef Field f
    cdef object val, raw
    cdef list lst
    cdef int kind
    cdef PyObject* hit

    if pos + 4 > n:
        oob()
    vt = pos - <int32_t>u32(b, pos)
    if vt < 0 or vt + 4 > n:
        oob()
    vt_len = u16(b, vt)
    if vt + vt_len > n:
        oob()

    cdef tuple args = PyTuple_New(nf)
    for i in range(nf):
        f = <Field>plan.fields[i]
        kind = f.kind
        o = u16(b, vt + f.voff) if f.voff + 2 <= vt_len else 0
        p = pos + o
        if o == 0:
            if kind == K_SCALAR or kind == K_ENUM:
                val = f.default
            elif f.optional:
                val = None
            elif kind >= K_LIST_TABLES and kind <= K_LIST_ENUMS:
                val = []
            elif kind == K_UNION:
                # No union member: same error as an unknown member.
                raise KeyError(None)
            else:
                raise ValueError(
                    f"flattrs: required field {plan.cls.__name__}.{f.name} is missing"
                )
        elif kind == K_SCALAR:
            if p + WIDTHS[f.stype] > n:
                oob()
            val = scalar(b, p, f.stype)
        elif kind == K_ENUM:
            if p + WIDTHS[f.stype] > n:
                oob()
            val = to_enum(f, scalar(b, p, f.stype))
        elif kind == K_STRING:
            val = read_str(b, n, p, True)
        elif kind == K_BYTES:
            val = read_str(b, n, p, False)
        elif kind == K_TABLE:
            val = read_table(<TablePlan>f.aux, b, n, indirect(b, n, p))
        elif kind == K_UNION:
            if p + 1 > n:
                oob()
            raw = PyLong_FromLong(b[p])
            hit = PyDict_GetItem(f.aux, raw)
            if hit is NULL:
                if b[p] == 0 and f.optional:
                    val = None
                else:
                    raise KeyError(raw)
            else:
                o = u16(b, vt + f.voff + 2) if f.voff + 4 <= vt_len else 0
                val = read_table(<TablePlan>hit, b, n, indirect(b, n, pos + o))
        else:
            # Vectors.
            p = indirect(b, n, p)
            count = u32(b, p)
            start = p + 4
            if kind == K_LIST_TABLES:
                w = 4
            elif kind == K_LIST_STRINGS:
                w = 4
            else:
                w = WIDTHS[f.stype]
            if start + count * w > n:
                oob()
            lst = PyList_New(<Py_ssize_t>count)
            for j in range(count):
                if kind == K_LIST_TABLES:
                    raw = read_table(<TablePlan>f.aux, b, n, indirect(b, n, start + 4 * j))
                elif kind == K_LIST_STRINGS:
                    raw = read_str(b, n, start + 4 * j, True)
                elif kind == K_LIST_SCALARS:
                    raw = scalar(b, start + w * j, f.stype)
                else:
                    raw = to_enum(f, scalar(b, start + w * j, f.stype))
                Py_INCREF(raw)
                PyList_SET_ITEM(lst, j, raw)
            val = lst
        Py_INCREF(val)
        PyTuple_SET_ITEM(args, i, val)
    return plan.cls(*args)
