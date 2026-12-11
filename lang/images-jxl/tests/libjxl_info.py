"""What libjxl itself reads from a JPEG XL file's headers, through ctypes
(the system libjxl.so, API 0.7 or later): basic info and the colour
encoding, with orientation kept as stored. Needs only the headers, so it
also works on header-only files."""
import ctypes
import ctypes.util


class BasicInfo(ctypes.Structure):
    _fields_ = [
        ("have_container", ctypes.c_int), ("xsize", ctypes.c_uint32), ("ysize", ctypes.c_uint32),
        ("bits_per_sample", ctypes.c_uint32), ("exponent_bits_per_sample", ctypes.c_uint32),
        ("intensity_target", ctypes.c_float), ("min_nits", ctypes.c_float), ("relative_to_max_display", ctypes.c_int),
        ("linear_below", ctypes.c_float), ("uses_original_profile", ctypes.c_int), ("have_preview", ctypes.c_int),
        ("have_animation", ctypes.c_int), ("orientation", ctypes.c_int), ("num_color_channels", ctypes.c_uint32),
        ("num_extra_channels", ctypes.c_uint32), ("alpha_bits", ctypes.c_uint32), ("alpha_exponent_bits", ctypes.c_uint32),
        ("alpha_premultiplied", ctypes.c_int), ("preview", ctypes.c_uint32 * 2), ("animation", ctypes.c_uint32 * 4),
        ("intrinsic_xsize", ctypes.c_uint32), ("intrinsic_ysize", ctypes.c_uint32), ("padding", ctypes.c_uint8 * 100),
    ]


class ColorEncoding(ctypes.Structure):
    _fields_ = [
        ("color_space", ctypes.c_int), ("white_point", ctypes.c_int), ("white_point_xy", ctypes.c_double * 2),
        ("primaries", ctypes.c_int), ("primaries_red_xy", ctypes.c_double * 2), ("primaries_green_xy", ctypes.c_double * 2),
        ("primaries_blue_xy", ctypes.c_double * 2), ("transfer_function", ctypes.c_int), ("gamma", ctypes.c_double),
        ("rendering_intent", ctypes.c_int),
    ]


_lib = ctypes.CDLL(ctypes.util.find_library("jxl") or "libjxl.so.0.7")
_lib.JxlDecoderCreate.restype = ctypes.c_void_p
_lib.JxlDecoderCreate.argtypes = [ctypes.c_void_p]
_lib.JxlDecoderDestroy.argtypes = [ctypes.c_void_p]
_lib.JxlDecoderSubscribeEvents.argtypes = [ctypes.c_void_p, ctypes.c_int]
_lib.JxlDecoderSetKeepOrientation.argtypes = [ctypes.c_void_p, ctypes.c_int]
_lib.JxlDecoderSetInput.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t]
_lib.JxlDecoderCloseInput.argtypes = [ctypes.c_void_p]
_lib.JxlDecoderProcessInput.argtypes = [ctypes.c_void_p]
_lib.JxlDecoderGetBasicInfo.argtypes = [ctypes.c_void_p, ctypes.POINTER(BasicInfo)]
_lib.JxlDecoderGetColorAsEncodedProfile.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ColorEncoding)]

BASIC_INFO, COLOR_ENCODING = 0x40, 0x100


def info(data):
    """(BasicInfo, ColorEncoding or None when the file holds an ICC profile)."""
    decoder = _lib.JxlDecoderCreate(None)
    try:
        _lib.JxlDecoderSubscribeEvents(decoder, BASIC_INFO | COLOR_ENCODING)
        _lib.JxlDecoderSetKeepOrientation(decoder, 1)
        buffer = ctypes.create_string_buffer(bytes(data), len(data))
        _lib.JxlDecoderSetInput(decoder, buffer, len(data))
        _lib.JxlDecoderCloseInput(decoder)
        basic = None
        while True:
            status = _lib.JxlDecoderProcessInput(decoder)
            if status == BASIC_INFO:
                basic = BasicInfo()
                _lib.JxlDecoderGetBasicInfo(decoder, ctypes.byref(basic))
            elif status == COLOR_ENCODING:
                color = ColorEncoding()
                ok = _lib.JxlDecoderGetColorAsEncodedProfile(decoder, None, 0, ctypes.byref(color)) == 0
                return basic, (color if ok else None)
            elif basic is not None and status in (1, 2):
                return basic, None  # an ICC profile, cut off or cut short
            else:
                raise ValueError(f"libjxl status {status} before the colour encoding")
    finally:
        _lib.JxlDecoderDestroy(decoder)
