#include "forwarded_arguments.h"

#include <algorithm>
#include <utility>

namespace {

// Validates strictly per RFC 3629: no overlong forms, no surrogates and
// nothing above U+10FFFF.
bool IsValidUtf8(const unsigned char* begin, const unsigned char* end) {
  const unsigned char* byte = begin;
  while (byte < end) {
    const unsigned char lead = *byte;
    std::size_t continuation_count;
    unsigned char second_min = 0x80;
    unsigned char second_max = 0xBF;
    if (lead < 0x80) {
      ++byte;
      continue;
    } else if (lead >= 0xC2 && lead <= 0xDF) {
      continuation_count = 1;
    } else if (lead >= 0xE0 && lead <= 0xEF) {
      continuation_count = 2;
      if (lead == 0xE0) {
        second_min = 0xA0;
      } else if (lead == 0xED) {
        second_max = 0x9F;
      }
    } else if (lead >= 0xF0 && lead <= 0xF4) {
      continuation_count = 3;
      if (lead == 0xF0) {
        second_min = 0x90;
      } else if (lead == 0xF4) {
        second_max = 0x8F;
      }
    } else {
      return false;
    }
    if (static_cast<std::size_t>(end - byte) <= continuation_count) {
      return false;
    }
    if (byte[1] < second_min || byte[1] > second_max) {
      return false;
    }
    for (std::size_t i = 2; i <= continuation_count; ++i) {
      if ((byte[i] & 0xC0) != 0x80) {
        return false;
      }
    }
    byte += continuation_count + 1;
  }
  return true;
}

}  // namespace

std::string EncodeForwardedArguments(
    const std::vector<std::string>& arguments) {
  std::string payload;
  for (const std::string& argument : arguments) {
    payload += argument;
    payload.push_back('\0');
  }
  return payload;
}

bool DecodeForwardedArguments(const void* data, std::size_t size,
                              std::vector<std::string>* arguments) {
  arguments->clear();
  if (size == 0) {
    return true;
  }
  if (data == nullptr || size > kMaxForwardedArgumentsSize) {
    return false;
  }
  const auto* begin = static_cast<const unsigned char*>(data);
  const unsigned char* const end = begin + size;
  std::vector<std::string> decoded;
  for (const unsigned char* start = begin; start < end;) {
    const unsigned char* terminator = std::find(start, end, '\0');
    if (terminator == end || !IsValidUtf8(start, terminator)) {
      return false;
    }
    decoded.emplace_back(reinterpret_cast<const char*>(start),
                         reinterpret_cast<const char*>(terminator));
    start = terminator + 1;
  }
  *arguments = std::move(decoded);
  return true;
}
