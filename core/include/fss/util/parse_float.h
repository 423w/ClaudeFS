// fss/util/parse_float.h: std::from_chars for floats, on every standard library (0.6.1).
//
// CFS reads numbers with std::from_chars because it ignores the locale: strtof under a German locale reads
// "0.5" as 0. But Apple's libc++ only got the floating-point overloads in macOS 26, and a plugin that needs the
// newest macOS is no use to anyone. So on Apple this calls strtof_l with the "C" locale instead, behind checks
// that make it accept what from_chars accepts and nothing more. Same contract, same rounding (both are exact:
// the nearest float), no allocation.
#pragma once

#include <charconv>
#include <system_error>

#if defined(__APPLE__)
#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdlib>
#include <xlocale.h>
#endif

namespace fss::util {

/// Parse a float at the start of [first, last). Same result type and meaning as std::from_chars: `ptr` is the
/// first character not used, `ec` is errc{} on success; on failure `value` is untouched.
inline std::from_chars_result parseFloat(const char* first, const char* last, float& value) noexcept
{
#if defined(__APPLE__)
    const std::from_chars_result bad{first, std::errc::invalid_argument};
    // strtof skips leading spaces and takes a leading '+' and hex ("0x1p3"); from_chars doesn't.
    const char* p = first;
    if (p != last && *p == '-')
        ++p;
    if (p == last || !((*p >= '0' && *p <= '9') || *p == '.' || *p == 'i' || *p == 'I' || *p == 'n' || *p == 'N'))
        return bad;
    // strtof needs a terminating zero and a string_view has none: copy to the stack. 63 characters is far more
    // than any float needs (the shortest exact form is at most 15).
    char buf[64];
    std::size_t n = std::min<std::size_t>(static_cast<std::size_t>(last - first), sizeof buf - 1);
    const std::size_t digits = static_cast<std::size_t>(p - first);
    if (n > digits + 1 && p[0] == '0' && (p[1] == 'x' || p[1] == 'X'))
        n = digits + 1; // "0x10" is the number 0 followed by text
    std::copy_n(first, n, buf);
    buf[n] = '\0';
    char* end = nullptr;
    const float v = ::strtof_l(buf, &end, LC_C_LOCALE);
    if (end == buf)
        return bad;
    const char* used = first + (end - buf);
    if (std::isinf(v) && *p != 'i' && *p != 'I') // "1e99": a number, but not one a float can hold
        return {used, std::errc::result_out_of_range};
    value = v;
    return {used, std::errc{}};
#else
    return std::from_chars(first, last, value);
#endif
}

} // namespace fss::util
