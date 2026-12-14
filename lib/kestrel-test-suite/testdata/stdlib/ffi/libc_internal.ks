// test: diagnostics
// stdlib: true

module Test

import std.ffi.(malloc) // ERROR(E629): module 'std.ffi' has no member 'malloc'
import std.ffi.(calloc) // ERROR(E629): module 'std.ffi' has no member 'calloc'
import std.ffi.(free) // ERROR(E629): module 'std.ffi' has no member 'free'
import std.ffi.(realloc) // ERROR(E629): module 'std.ffi' has no member 'realloc'
import std.ffi.(posixMemalign) // ERROR(E629): module 'std.ffi' has no member 'posixMemalign'
import std.ffi.(memcpy) // ERROR(E629): module 'std.ffi' has no member 'memcpy'
import std.ffi.(memmove) // ERROR(E629): module 'std.ffi' has no member 'memmove'
import std.ffi.(memset) // ERROR(E629): module 'std.ffi' has no member 'memset'
import std.ffi.(memmem) // ERROR(E629): module 'std.ffi' has no member 'memmem'
import std.ffi.(memcmp) // ERROR(E629): module 'std.ffi' has no member 'memcmp'
