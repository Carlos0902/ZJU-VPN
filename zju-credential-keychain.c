/*
 * Minimal macOS Keychain helper for ZJU-VPN saved login credentials.
 *
 * The credential payload (username + newline + password) is read from stdin
 * and written to the current user's default login keychain.  Secrets are only
 * transported over stdin/stdout and never accepted on the command line.
 *
 * Exit codes: 0 success, 1 not found (get), 2 error/unavailable.
 */
#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>
#include <unistd.h>

#define SERVICE_NAME "ZJU-VPN"
#define ACCOUNT_NAME "saved-login"

static void print_status(const char *operation, OSStatus status) {
  CFStringRef message = SecCopyErrorMessageString(status, NULL);
  char buffer[512];
  if (message != NULL &&
      CFStringGetCString(message, buffer, sizeof(buffer), kCFStringEncodingUTF8)) {
    fprintf(stderr, "zju-credential-keychain: %s failed: %s (%d)\n",
            operation, buffer, (int)status);
  } else {
    fprintf(stderr, "zju-credential-keychain: %s failed (status %d)\n",
            operation, (int)status);
  }
  if (message != NULL) {
    CFRelease(message);
  }
}

/* Only the logged-in user's own default file-based login keychain may be used. */
static OSStatus copy_user_keychain(SecKeychainRef *result) {
  if (geteuid() == 0 || getuid() == 0) {
    fprintf(stderr, "zju-credential-keychain: refusing to run as root\n");
    return errSecAuthFailed;
  }
  struct passwd *user = getpwuid(getuid());
  if (user == NULL || user->pw_dir == NULL || user->pw_dir[0] != '/') {
    fprintf(stderr, "zju-credential-keychain: cannot determine user home\n");
    return errSecAuthFailed;
  }

  SecKeychainRef keychain = NULL;
  OSStatus status = SecKeychainCopyDefault(&keychain);
  if (status != errSecSuccess || keychain == NULL) {
    print_status("open default keychain", status);
    return status == errSecSuccess ? errSecInternalError : status;
  }

  char path[PATH_MAX];
  UInt32 path_length = (UInt32)sizeof(path);
  status = SecKeychainGetPath(keychain, &path_length, path);
  if (status != errSecSuccess) {
    print_status("locate default keychain", status);
    CFRelease(keychain);
    return status;
  }
  path[sizeof(path) - 1] = '\0';
  if (path_length < sizeof(path)) {
    path[path_length] = '\0';
  }

  size_t home_length = strlen(user->pw_dir);
  if (strcmp(path, "/Library/Keychains/System.keychain") == 0 ||
      strncmp(path, user->pw_dir, home_length) != 0 ||
      (path[home_length] != '/' && path[home_length] != '\0')) {
    fprintf(stderr, "zju-credential-keychain: refusing non-user keychain\n");
    CFRelease(keychain);
    return errSecAuthFailed;
  }

  *result = keychain;
  return errSecSuccess;
}

static CFMutableDictionaryRef make_base_query(void) {
  CFMutableDictionaryRef query = CFDictionaryCreateMutable(
      NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  if (query == NULL) {
    return NULL;
  }
  CFDictionarySetValue(query, kSecClass, kSecClassGenericPassword);
  CFDictionarySetValue(query, kSecAttrService, CFSTR(SERVICE_NAME));
  CFDictionarySetValue(query, kSecAttrAccount, CFSTR(ACCOUNT_NAME));
  return query;
}

/* kSecUseKeychain is only valid for SecItemAdd. */
static CFMutableDictionaryRef make_add_query(SecKeychainRef keychain) {
  CFMutableDictionaryRef query = make_base_query();
  if (query != NULL) {
    CFDictionarySetValue(query, kSecUseKeychain, keychain);
  }
  return query;
}

/* Search, update and delete queries must scope with kSecMatchSearchList. */
static CFMutableDictionaryRef make_search_query(SecKeychainRef keychain) {
  CFMutableDictionaryRef query = make_base_query();
  if (query == NULL) {
    return NULL;
  }
  const void *keychains[] = {keychain};
  CFArrayRef list = CFArrayCreate(NULL, keychains, 1, &kCFTypeArrayCallBacks);
  if (list == NULL) {
    CFRelease(query);
    return NULL;
  }
  CFDictionarySetValue(query, kSecMatchSearchList, list);
  CFRelease(list);
  return query;
}

static unsigned char *read_stdin(size_t *out_length) {
  size_t capacity = 4096;
  size_t length = 0;
  unsigned char *buffer = malloc(capacity);
  if (buffer == NULL) {
    return NULL;
  }
  for (;;) {
    if (length == capacity) {
      if (capacity >= 1024 * 1024) {
        free(buffer);
        return NULL;
      }
      capacity *= 2;
      unsigned char *grown = realloc(buffer, capacity);
      if (grown == NULL) {
        free(buffer);
        return NULL;
      }
      buffer = grown;
    }
    size_t count = fread(buffer + length, 1, capacity - length, stdin);
    length += count;
    if (count == 0) {
      if (ferror(stdin)) {
        free(buffer);
        return NULL;
      }
      break;
    }
  }
  *out_length = length;
  return buffer;
}

static int store_secret(SecKeychainRef keychain) {
  size_t length = 0;
  unsigned char *bytes = read_stdin(&length);
  if (bytes == NULL || length == 0) {
    free(bytes);
    fprintf(stderr, "zju-credential-keychain: empty or unreadable credential\n");
    return 2;
  }
  CFDataRef data = CFDataCreate(NULL, bytes, (CFIndex)length);
  free(bytes);
  if (data == NULL) {
    fprintf(stderr, "zju-credential-keychain: out of memory\n");
    return 2;
  }

  CFMutableDictionaryRef changes = CFDictionaryCreateMutable(
      NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  if (changes == NULL) {
    CFRelease(data);
    fprintf(stderr, "zju-credential-keychain: out of memory\n");
    return 2;
  }
  CFDictionarySetValue(changes, kSecValueData, data);

  CFMutableDictionaryRef query = make_search_query(keychain);
  if (query == NULL) {
    CFRelease(changes);
    CFRelease(data);
    fprintf(stderr, "zju-credential-keychain: out of memory\n");
    return 2;
  }
  OSStatus status = SecItemUpdate(query, changes);
  CFRelease(query);

  if (status == errSecItemNotFound) {
    query = make_add_query(keychain);
    if (query != NULL) {
      CFDictionarySetValue(query, kSecValueData, data);
      CFDictionarySetValue(query, kSecAttrLabel, CFSTR("ZJU-VPN saved login"));
      CFDictionarySetValue(query, kSecAttrDescription,
                           CFSTR("ZJU-VPN saved login credential"));
      status = SecItemAdd(query, NULL);
      CFRelease(query);
    } else {
      status = errSecAllocate;
    }
  }
  if (status == errSecDuplicateItem) {
    /* Another process created it between update and add; update it now. */
    query = make_search_query(keychain);
    if (query != NULL) {
      status = SecItemUpdate(query, changes);
      CFRelease(query);
    } else {
      status = errSecAllocate;
    }
  }

  CFRelease(changes);
  CFRelease(data);
  if (status != errSecSuccess) {
    print_status("save credential", status);
    return 2;
  }
  return 0;
}

static int load_secret(SecKeychainRef keychain) {
  CFMutableDictionaryRef query = make_search_query(keychain);
  if (query == NULL) {
    fprintf(stderr, "zju-credential-keychain: out of memory\n");
    return 2;
  }
  CFDictionarySetValue(query, kSecReturnData, kCFBooleanTrue);
  CFDictionarySetValue(query, kSecMatchLimit, kSecMatchLimitOne);

  CFTypeRef result = NULL;
  OSStatus status = SecItemCopyMatching(query, &result);
  CFRelease(query);
  if (status == errSecItemNotFound) {
    return 1;
  }
  if (status != errSecSuccess) {
    print_status("read credential", status);
    return 2;
  }
  if (result == NULL || CFGetTypeID(result) != CFDataGetTypeID()) {
    if (result != NULL) CFRelease(result);
    fprintf(stderr, "zju-credential-keychain: invalid credential data\n");
    return 2;
  }
  CFDataRef data = (CFDataRef)result;
  CFIndex length = CFDataGetLength(data);
  if (length > 0 &&
      fwrite(CFDataGetBytePtr(data), 1, (size_t)length, stdout) !=
          (size_t)length) {
    CFRelease(data);
    fprintf(stderr, "zju-credential-keychain: cannot write credential\n");
    return 2;
  }
  CFRelease(data);
  if (fflush(stdout) != 0) {
    fprintf(stderr, "zju-credential-keychain: cannot write credential\n");
    return 2;
  }
  return 0;
}

static int delete_secret(SecKeychainRef keychain) {
  CFMutableDictionaryRef query = make_search_query(keychain);
  if (query == NULL) {
    fprintf(stderr, "zju-credential-keychain: out of memory\n");
    return 2;
  }
  OSStatus status = SecItemDelete(query);
  CFRelease(query);
  if (status == errSecSuccess || status == errSecItemNotFound) {
    return 0;
  }
  print_status("delete credential", status);
  return 2;
}

int main(int argc, char **argv) {
  if (argc != 2 ||
      (strcmp(argv[1], "get") != 0 && strcmp(argv[1], "set") != 0 &&
       strcmp(argv[1], "delete") != 0)) {
    fprintf(stderr, "Usage: zju-credential-keychain get|set|delete\n");
    return 2;
  }

  SecKeychainRef keychain = NULL;
  OSStatus status = copy_user_keychain(&keychain);
  if (status != errSecSuccess) {
    return 2;
  }
  /* Never block waiting for a GUI unlock prompt; callers fall back to manual input. */
  SecKeychainSetUserInteractionAllowed(false);

  int code;
  if (strcmp(argv[1], "set") == 0) {
    code = store_secret(keychain);
  } else if (strcmp(argv[1], "get") == 0) {
    code = load_secret(keychain);
  } else {
    code = delete_secret(keychain);
  }
  CFRelease(keychain);
  return code;
}
