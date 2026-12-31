#pragma once

#include <Security/Security.h>

/// Returns a retained reference to the file-based system keychain.
OSStatus DBOpenSystemKeychain(SecKeychainRef _Nullable * _Nonnull CF_RETURNS_RETAINED keychain);
