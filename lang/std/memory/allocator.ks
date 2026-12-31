// Allocator protocol and implementations

module std.memory

import std.result.(Optional)
import std.memory.(Layout, RawPointer, Pointer)
import std.ffi.(malloc, calloc, free, realloc, posixMemalign, memcpy, memset)
import std.numeric.(Int64, UInt64)
import std.core.(Defaultable)

/// Protocol for raw-memory allocators.
///
/// `Allocator` is the indirection collections use so they can be parameterised
/// over allocation strategy (e.g. `Array[T, A]`, `Buffer[T, A]`, custom
/// arenas). Every method is `mutating` so stateful allocators (arenas,
/// pools) can update their bookkeeping; stateless wrappers around `malloc`
/// don't need to.
///
/// # Examples
///
/// ```
/// var alloc = SystemAllocator();
/// if let .Some(p) = alloc.allocate(Layout.of[Int64]()) {
///     // ... use p ...
///     unsafe { alloc.deallocate(p, Layout.of[Int64]()) }
/// }
/// ```
public protocol Allocator {
    /// Returns a pointer to a fresh region matching `layout`, or `.None`
    /// when allocation fails. Returned memory is uninitialised.
    mutating func allocate(layout: Layout) -> RawPointer?

    /// Like `allocate`, but every byte of the returned region is zero.
    /// The default allocates and then zeroes; an allocator that can get
    /// zeroed memory more cheaply (`calloc`) overrides it.
    mutating func allocateZeroed(layout: Layout) -> RawPointer?

    /// Releases memory previously returned by `allocate` / `reallocate`.
    /// `layout` must match the layout used to obtain the pointer.
    ///
    /// # Safety
    ///
    /// `ptr` must have been produced by this allocator (or a clone of it)
    /// for `layout`. Mismatching the layout, double-freeing, or freeing a
    /// pointer from another allocator is undefined behavior.
    unsafe mutating func deallocate(ptr: RawPointer, layout: Layout)

    /// Resizes the allocation at `ptr` from `oldLayout` to `newLayout`.
    /// On failure the original allocation is left intact and `.None` is
    /// returned. On success the old pointer must not be reused — use the
    /// returned pointer instead.
    unsafe mutating func reallocate(ptr: RawPointer, oldLayout: Layout, newLayout: Layout) -> RawPointer?
}

/// The byte count to pass to libc for a `size`-byte request: `size`, or 1
/// when `size` is 0.
///
/// Zero-byte blocks are real (an `Array` of a zero-sized type grows its
/// capacity without needing bytes), but libc treats them unevenly:
/// `realloc(p, 0)` frees `p` and returns null, which reads as failure, and
/// `malloc(0)` may return null on some platforms. Asking for one byte gives
/// every zero-size request a unique, freeable, non-null block.
func libcByteCount(size: Int64) -> Int64 {
    if size == 0 { 1 } else { size }
}

/// `Allocator` backed by libc `malloc`/`free`/`realloc`. Used as the
/// default `GlobalAllocator` and by every collection that doesn't pick a
/// custom allocator.
///
/// # Memory Model
///
/// Stateless: the struct holds no fields. All bookkeeping lives in libc's
/// heap. Cloning or copying the allocator has no effect on the heap state.
public struct SystemAllocator: Allocator, Defaultable {
    /// @name Default
    /// Builds a stateless system allocator. No heap interaction occurs here.
    public init() {}

    /// Allocates storage with the requested alignment. Naturally aligned
    /// layouts use `malloc`; over-aligned layouts use `posix_memalign`.
    public mutating func allocate(layout: Layout) -> RawPointer? {
        if layout.size < 0 or not layout.alignment.isPowerOfTwo {
            return .None
        };

        let naturalAlignment = Layout.of[RawPointer]().alignment;
        let size = libcByteCount(layout.size);
        if layout.alignment <= naturalAlignment {
            let ptr = unsafe malloc(size);
            if ptr.isNull {
                .None
            } else {
                .Some(ptr)
            }
        } else {
            var ptr = RawPointer.nullPointer();
            let status = unsafe posixMemalign(
                Pointer(to: ptr).asRaw(),
                layout.alignment,
                size
            );
            if status != 0 or ptr.isNull {
                .None
            } else {
                .Some(ptr)
            }
        }
    }

    /// Zeroed storage from `calloc` when the alignment is natural, so a large
    /// block's pages stay untouched until written. Over-aligned layouts
    /// allocate and zero.
    public mutating func allocateZeroed(layout: Layout) -> RawPointer? {
        if layout.size < 0 or not layout.alignment.isPowerOfTwo {
            return .None
        };
        if layout.alignment > Layout.of[RawPointer]().alignment {
            let result = self.allocate(layout);
            if let .Some(ptr) = result {
                if layout.size > 0 { let _ = unsafe memset(ptr, 0, layout.size); }
            }
            return result
        }
        let ptr = unsafe calloc(1, libcByteCount(layout.size));
        if ptr.isNull { .None } else { .Some(ptr) }
    }

    /// Calls `free(ptr)`. The `layout` argument is ignored — kept for
    /// protocol conformance; allocators that need it (arenas) use it.
    public unsafe mutating func deallocate(ptr: RawPointer, layout: Layout) {
        unsafe free(ptr)
    }

    /// Resizes while preserving the requested alignment. When either layout
    /// is over-aligned, this allocates a new block, copies the common prefix,
    /// and frees the old block only after allocation succeeds.
    public unsafe mutating func reallocate(ptr: RawPointer, oldLayout: Layout, newLayout: Layout) -> RawPointer? {
        if oldLayout.size < 0 or not oldLayout.alignment.isPowerOfTwo or
            newLayout.size < 0 or not newLayout.alignment.isPowerOfTwo {
            return .None
        };

        let naturalAlignment = Layout.of[RawPointer]().alignment;
        if oldLayout.alignment <= naturalAlignment and newLayout.alignment <= naturalAlignment {
            let newPtr = unsafe realloc(ptr, libcByteCount(newLayout.size));
            if newPtr.isNull {
                .None
            } else {
                .Some(newPtr)
            }
        } else {
            match self.allocate(newLayout) {
                .Some(newPtr) => {
                    let copySize: Int64 = if oldLayout.size < newLayout.size {
                        oldLayout.size
                    } else {
                        newLayout.size
                    };
                    if copySize > 0 {
                        unsafe memcpy(newPtr, ptr, copySize);
                    };
                    unsafe free(ptr);
                    .Some(newPtr)
                },
                .None => .None
            }
        }
    }
}

extend Allocator {
    /// Default `allocateZeroed`: `allocate`, then zero the bytes.
    public mutating func allocateZeroed(layout: Layout) -> RawPointer? {
        let result = self.allocate(layout);
        if let .Some(ptr) = result {
            if layout.size > 0 { let _ = unsafe memset(ptr, 0, layout.size); }
        }
        result
    }
}

// ============================================================================
// BUFFER HELPERS (zero-size aware)
// ============================================================================

/// Element buffers go through these instead of calling the allocator
/// directly. A buffer whose layout has size 0 (any count of a zero-sized
/// element type) never touches the allocator: it gets an aligned, non-null
/// dangling pointer that is never dereferenced, and freeing it is a no-op.
/// This is Rust's `RawVec` rule. Allocators then never see a 0-byte request,
/// which libc can't honor reliably (`realloc(p, 0)` frees `p`).
extend Allocator {
    /// `allocate`, or a dangling pointer for a zero-size layout.
    mutating func allocateBuffer(layout: Layout) -> RawPointer? {
        if layout.size == 0 { return .Some(danglingPointer(for: layout)) }
        self.allocate(layout)
    }

    /// `allocateZeroed`, or a dangling pointer for a zero-size layout.
    mutating func allocateZeroedBuffer(layout: Layout) -> RawPointer? {
        if layout.size == 0 { return .Some(danglingPointer(for: layout)) }
        self.allocateZeroed(layout)
    }

    /// `deallocate`, skipped for a zero-size layout (its pointer is dangling).
    unsafe mutating func deallocateBuffer(ptr: RawPointer, layout: Layout) {
        if layout.size == 0 { return; }
        unsafe self.deallocate(ptr, layout)
    }

    /// `reallocate`, routing either side being zero-size through the helpers
    /// above so a dangling pointer is never passed to the allocator.
    unsafe mutating func reallocateBuffer(ptr: RawPointer, oldLayout: Layout, newLayout: Layout) -> RawPointer? {
        if oldLayout.size == 0 { return self.allocateBuffer(newLayout) }
        if newLayout.size == 0 {
            unsafe self.deallocate(ptr, oldLayout);
            return .Some(danglingPointer(for: newLayout))
        }
        unsafe self.reallocate(ptr, oldLayout, newLayout)
    }
}

/// A non-null pointer aligned for `layout`, standing in for a zero-size
/// buffer. Its address is the alignment itself, which no allocation returns.
func danglingPointer(for layout: Layout) -> RawPointer {
    RawPointer(address: UInt64(bitPattern: layout.alignment))
}

/// Project-wide default allocator, aliased to `SystemAllocator`. Override
/// at the project level if a global custom allocator is needed.
public type GlobalAllocator = SystemAllocator

// `ArenaAllocator` lives in arena.ks.
