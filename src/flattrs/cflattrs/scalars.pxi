# Scalar type codes shared by the compiled reader and writer.

cpdef enum:
    S_BOOL = 0
    S_U8 = 1
    S_U16 = 2
    S_U32 = 3
    S_U64 = 4
    S_I8 = 5
    S_I16 = 6
    S_I32 = 7
    S_I64 = 8
    S_F32 = 9
    S_F64 = 10

cdef int[11] WIDTHS = [1, 1, 2, 4, 8, 1, 2, 4, 8, 4, 8]

SCALAR_CODES = {
    "Bool": S_BOOL,
    "Uint8": S_U8,
    "Uint16": S_U16,
    "Uint32": S_U32,
    "Uint64": S_U64,
    "Int8": S_I8,
    "Int16": S_I16,
    "Int32": S_I32,
    "Int64": S_I64,
    "Float32": S_F32,
    "Float64": S_F64,
}
