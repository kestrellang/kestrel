// The parts of libzstd's stable streaming API (zstd.h) this package uses.

module zstd.ffi

@extern(.C, mangleName: "ZSTD_createDCtx")
func ZSTD_createDCtx() -> RawPointer

@extern(.C, mangleName: "ZSTD_freeDCtx")
func ZSTD_freeDCtx(dctx: RawPointer) -> Int64

@extern(.C, mangleName: "ZSTD_DCtx_setParameter")
func ZSTD_DCtx_setParameter(dctx: RawPointer, param: Int32, value: Int32) -> Int64

/// `output` and `input` point at `ZSTD_outBuffer` / `ZSTD_inBuffer`:
/// three words each, pointer, size, position.
@extern(.C, mangleName: "ZSTD_decompressStream")
func ZSTD_decompressStream(dctx: RawPointer, output: RawPointer, input: RawPointer) -> Int64

@extern(.C, mangleName: "ZSTD_createCCtx")
func ZSTD_createCCtx() -> RawPointer

@extern(.C, mangleName: "ZSTD_freeCCtx")
func ZSTD_freeCCtx(cctx: RawPointer) -> Int64

@extern(.C, mangleName: "ZSTD_CCtx_setParameter")
func ZSTD_CCtx_setParameter(cctx: RawPointer, param: Int32, value: Int32) -> Int64

@extern(.C, mangleName: "ZSTD_compressStream2")
func ZSTD_compressStream2(cctx: RawPointer, output: RawPointer, input: RawPointer, endOp: Int32) -> Int64

@extern(.C, mangleName: "ZSTD_isError")
func ZSTD_isError(code: Int64) -> UInt32

@extern(.C, mangleName: "ZSTD_getErrorName")
func ZSTD_getErrorName(code: Int64) -> RawPointer

@extern(.C, mangleName: "ZSTD_minCLevel")
func ZSTD_minCLevel() -> Int32

@extern(.C, mangleName: "ZSTD_maxCLevel")
func ZSTD_maxCLevel() -> Int32

// Parameter and directive values from zstd.h.
let dWindowLogMax: Int32 = 100
let cCompressionLevel: Int32 = 100
let cChecksumFlag: Int32 = 201
let endContinue: Int32 = 0
let endFrame: Int32 = 2
