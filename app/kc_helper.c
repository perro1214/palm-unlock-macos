#include <stdbool.h>
#include <Security/Security.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
OSStatus palm_kc_set_ui_allowed(bool allowed) {
    return SecKeychainSetUserInteractionAllowed(allowed ? true : false);
}
#pragma clang diagnostic pop
