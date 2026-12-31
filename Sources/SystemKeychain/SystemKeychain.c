#include "SystemKeychain.h"

OSStatus DBOpenSystemKeychain(SecKeychainRef _Nullable * _Nonnull keychain) {
    // A launchd daemon has no user data protection keychain (Apple TN3137).
    // Keep both the service and its installer bound to this exact file.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    OSStatus status = SecKeychainOpen("/Library/Keychains/System.keychain", keychain);
#pragma clang diagnostic pop
    return status;
}
