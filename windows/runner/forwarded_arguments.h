#ifndef RUNNER_FORWARDED_ARGUMENTS_H_
#define RUNNER_FORWARDED_ARGUMENTS_H_

#include <cstddef>
#include <string>
#include <vector>

// The wire format a later launch uses to hand its command line arguments to
// the running instance: each UTF-8 argument followed by a NUL byte. Kept free
// of Windows headers so it can be tested on its own.

// Payloads beyond this cannot come from a real launch: a Windows command line
// has at most 32767 UTF-16 code units, each of which takes at most three
// UTF-8 bytes, and every separator between arguments becomes one NUL byte.
constexpr std::size_t kMaxForwardedArgumentsSize = 3 * 32767;

std::string EncodeForwardedArguments(const std::vector<std::string>& arguments);

// Decodes |size| bytes at |data| into |arguments|. Returns false, leaving
// |arguments| empty, unless the payload is well-formed: within
// kMaxForwardedArgumentsSize, every argument terminated by NUL and valid
// UTF-8. An empty payload carries no arguments; |data| may then be null.
bool DecodeForwardedArguments(const void* data, std::size_t size,
                              std::vector<std::string>* arguments);

#endif  // RUNNER_FORWARDED_ARGUMENTS_H_
