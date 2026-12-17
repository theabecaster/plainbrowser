//go:build plaindev && darwin && cgo

package main

// The plain-dev item in the login Keychain (build/plain-dev-cli-proof/
// keychain-acl.md has the proof on macOS 27). One generic password, service
// com.plainbrowser.plain-dev.<env>, account plain-dev, created by this
// binary with an access list that trusts this exact binary alone (its
// ad-hoc signature's cdhash) and so a partition of that cdhash only:
// another program, `security` included, gets nothing without the owner's
// login password. Keychain prompts stay off for every call but Adopt, so
// the CLI never leaves a dialog on the screen. Each read also checks the
// access list, so an item someone planted with an open list is refused.
// The SecKeychain calls are deprecated; they still hold on macOS 27.

/*
#cgo CFLAGS: -Wno-deprecated-declarations
#cgo LDFLAGS: -framework Security -framework CoreFoundation
#include <Security/Security.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>

// Exported by Security.framework, not in its public headers (the
// `security` tool reads an access list's requirement with it).
extern OSStatus SecTrustedApplicationCopyRequirement(SecTrustedApplicationRef appRef, SecRequirementRef *requirement);

#define PD_ACL_OPEN    -9001
#define PD_ACL_OTHER   -9002
#define PD_PARTITION   -9003
#define PD_SELF        -9004

// pd_self_cdhash writes this binary's cdhash as lowercase hex.
static OSStatus pd_self_cdhash(char *out, size_t n) {
	SecCodeRef code = NULL;
	OSStatus st = SecCodeCopySelf(kSecCSDefaultFlags, &code);
	if (st) return st;
	SecStaticCodeRef sc = NULL;
	st = SecCodeCopyStaticCode(code, kSecCSDefaultFlags, &sc);
	CFRelease(code);
	if (st) return st;
	CFDictionaryRef info = NULL;
	st = SecCodeCopySigningInformation(sc, kSecCSDefaultFlags, &info);
	CFRelease(sc);
	if (st) return st;
	CFDataRef h = CFDictionaryGetValue(info, kSecCodeInfoUnique);
	if (!h || (size_t)CFDataGetLength(h) * 2 + 1 > n) { CFRelease(info); return PD_SELF; }
	const UInt8 *p = CFDataGetBytePtr(h);
	for (CFIndex i = 0; i < CFDataGetLength(h); i++) snprintf(out + i * 2, 3, "%02x", p[i]);
	CFRelease(info);
	return 0;
}

static int pd_has(CFArrayRef a, CFStringRef v) {
	return a && CFArrayContainsValue(a, CFRangeMake(0, CFArrayGetCount(a)), v);
}

static void pd_lower(char *s) { for (; *s; s++) *s = tolower((unsigned char)*s); }

// pd_check_acl: decrypt is allowed to one application, required by this
// binary's cdhash; the partition list names that cdhash and nothing else.
static OSStatus pd_check_acl(SecKeychainItemRef it, const char *self) {
	SecAccessRef access = NULL;
	OSStatus st = SecKeychainItemCopyAccess(it, &access);
	if (st) return st;
	CFArrayRef acls = NULL;
	st = SecAccessCopyACLList(access, &acls);
	CFRelease(access);
	if (st) return st;
	OSStatus res = 0;
	int sawDecrypt = 0, sawPartition = 0;
	char want[64];
	snprintf(want, sizeof want, "cdhash:%s", self);
	for (CFIndex i = 0; i < CFArrayGetCount(acls) && !res; i++) {
		SecACLRef acl = (SecACLRef)CFArrayGetValueAtIndex(acls, i);
		CFArrayRef auths = SecACLCopyAuthorizations(acl);
		CFArrayRef apps = NULL;
		CFStringRef desc = NULL;
		SecKeychainPromptSelector sel;
		if (SecACLCopyContents(acl, &apps, &desc, &sel)) { if (auths) CFRelease(auths); res = PD_ACL_OTHER; break; }
		if (pd_has(auths, kSecACLAuthorizationDecrypt) || pd_has(auths, kSecACLAuthorizationAny)) {
			sawDecrypt = 1;
			if (!apps) res = PD_ACL_OPEN;
			else if (CFArrayGetCount(apps) != 1) res = PD_ACL_OTHER;
			else {
				SecRequirementRef req = NULL;
				CFStringRef rs = NULL;
				char buf[512] = {0};
				if (SecTrustedApplicationCopyRequirement((SecTrustedApplicationRef)CFArrayGetValueAtIndex(apps, 0), &req) || !req ||
					SecRequirementCopyString(req, kSecCSDefaultFlags, &rs) || !rs ||
					!CFStringGetCString(rs, buf, sizeof buf, kCFStringEncodingUTF8)) res = PD_ACL_OTHER;
				else {
					pd_lower(buf);
					char exp[80];
					snprintf(exp, sizeof exp, "cdhash h\"%s\"", self);
					if (strcmp(buf, exp) != 0) res = PD_ACL_OTHER;
				}
				if (rs) CFRelease(rs);
				if (req) CFRelease(req);
			}
		}
		if (!res && pd_has(auths, kSecACLAuthorizationPartitionID)) {
			sawPartition = 1;
			char d[4096] = {0};
			if (!desc || !CFStringGetCString(desc, d, sizeof d, kCFStringEncodingUTF8)) res = PD_PARTITION;
			else {
				// The description is a property list, sometimes hex-encoded.
				size_t n = strlen(d), hex = n > 0 && n % 2 == 0;
				for (size_t k = 0; k < n && hex; k++) hex = isxdigit((unsigned char)d[k]);
				char p[4096] = {0};
				if (hex) {
					for (size_t k = 0; k + 1 < n && k / 2 < sizeof p - 1; k += 2) {
						unsigned int c; sscanf(d + k, "%2x", &c); p[k / 2] = (char)c;
					}
				} else strncpy(p, d, sizeof p - 1);
				pd_lower(p);
				if (!strstr(p, want) || strstr(p, "apple-tool:") || strstr(p, "apple:") || strstr(p, "teamid:")) res = PD_PARTITION;
				else {
					// No second cdhash.
					char *first = strstr(p, "cdhash:");
					if (first && strstr(first + 7, "cdhash:")) res = PD_PARTITION;
				}
			}
		}
		if (apps) CFRelease(apps);
		if (desc) CFRelease(desc);
		if (auths) CFRelease(auths);
	}
	CFRelease(acls);
	if (!res && (!sawDecrypt || !sawPartition)) res = PD_ACL_OTHER;
	return res;
}

static OSStatus pd_find(const char *svc, const char *acct, SecKeychainItemRef *it, UInt32 *len, void **data) {
	return SecKeychainFindGenericPassword(NULL, (UInt32)strlen(svc), svc, (UInt32)strlen(acct), acct, len, data, it);
}

static OSStatus pd_load(const char *svc, const char *acct, UInt32 *len, void **data) {
	SecKeychainSetUserInteractionAllowed(false);
	char self[64];
	OSStatus st = pd_self_cdhash(self, sizeof self);
	if (st) return st;
	SecKeychainItemRef it = NULL;
	st = pd_find(svc, acct, &it, NULL, NULL);
	if (st) return st;
	st = pd_check_acl(it, self);
	if (!st) st = SecKeychainItemCopyContent(it, NULL, NULL, len, data);
	CFRelease(it);
	return st;
}

static OSStatus pd_create(const char *svc, const char *acct, const void *data, UInt32 len) {
	SecKeychainSetUserInteractionAllowed(false);
	SecTrustedApplicationRef me = NULL;
	OSStatus st = SecTrustedApplicationCreateFromPath(NULL, &me); // NULL: this binary
	if (st) return st;
	const void *apps[] = { me };
	CFArrayRef list = CFArrayCreate(NULL, apps, 1, &kCFTypeArrayCallBacks);
	SecAccessRef access = NULL;
	st = SecAccessCreate(CFSTR("plain-dev"), list, &access);
	CFRelease(list);
	CFRelease(me);
	if (st) return st;
	SecKeychainAttribute attrs[2] = {
		{ kSecServiceItemAttr, (UInt32)strlen(svc), (void *)svc },
		{ kSecAccountItemAttr, (UInt32)strlen(acct), (void *)acct },
	};
	SecKeychainAttributeList al = { 2, attrs };
	st = SecKeychainItemCreateFromContent(kSecGenericPasswordItemClass, &al, len, data, NULL, access, NULL);
	CFRelease(access);
	return st;
}

static OSStatus pd_save(const char *svc, const char *acct, const void *data, UInt32 len) {
	SecKeychainSetUserInteractionAllowed(false);
	char self[64];
	OSStatus st = pd_self_cdhash(self, sizeof self);
	if (st) return st;
	SecKeychainItemRef it = NULL;
	st = pd_find(svc, acct, &it, NULL, NULL);
	if (st) return st;
	st = pd_check_acl(it, self);
	if (!st) st = SecKeychainItemModifyAttributesAndData(it, NULL, len, data);
	CFRelease(it);
	return st;
}

static OSStatus pd_delete(const char *svc, const char *acct) {
	SecKeychainSetUserInteractionAllowed(false);
	SecKeychainItemRef it = NULL;
	OSStatus st = pd_find(svc, acct, &it, NULL, NULL);
	if (st) return st;
	st = SecKeychainItemDelete(it);
	CFRelease(it);
	return st;
}

// pd_read_prompting reads with prompts on: the owner approves an upgraded
// build with his password.
static OSStatus pd_read_prompting(const char *svc, const char *acct, UInt32 *len, void **data) {
	SecKeychainSetUserInteractionAllowed(true);
	OSStatus st = pd_find(svc, acct, NULL, len, data);
	SecKeychainSetUserInteractionAllowed(false);
	return st;
}

static void pd_free(void *data) { SecKeychainItemFreeContent(NULL, data); }
*/
import "C"

import (
	"fmt"
	"unsafe"
)

const agentKeychainAccount = "plain-dev"

func keychainStore(env string) secretStore {
	return &keychain{service: "com.plainbrowser.plain-dev." + env}
}

type keychain struct{ service string }

func kcErr(st C.OSStatus) error {
	switch st {
	case 0:
		return nil
	case C.errSecItemNotFound:
		return errNoItem
	case C.PD_ACL_OPEN:
		return fmt.Errorf("the item's access list lets any program read it: refused (planted?); forget it and provision again")
	case C.PD_ACL_OTHER, C.PD_PARTITION:
		return fmt.Errorf("the item does not belong to this build (after an upgrade the owner runs `plain-dev adopt` at the Mac; else forget it and provision again)")
	case C.PD_SELF:
		return fmt.Errorf("cannot read this binary's signature (sign it: codesign -s - plain-dev)")
	case C.errSecAuthFailed, C.errSecInteractionNotAllowed:
		return fmt.Errorf("the Keychain refused this build (OSStatus %d): another program changed the item, or this is a new build (owner: `plain-dev adopt`)", int(st))
	}
	return fmt.Errorf("Keychain OSStatus %d", int(st))
}

func (k *keychain) cstr() (*C.char, *C.char) {
	return C.CString(k.service), C.CString(agentKeychainAccount)
}

func (k *keychain) Load() ([]byte, error) {
	s, a := k.cstr()
	defer C.free(unsafe.Pointer(s))
	defer C.free(unsafe.Pointer(a))
	var n C.UInt32
	var p unsafe.Pointer
	if err := kcErr(C.pd_load(s, a, &n, &p)); err != nil {
		return nil, err
	}
	defer C.pd_free(p)
	return C.GoBytes(p, C.int(n)), nil
}

func (k *keychain) Create(b []byte) error {
	s, a := k.cstr()
	defer C.free(unsafe.Pointer(s))
	defer C.free(unsafe.Pointer(a))
	cb := C.CBytes(b)
	defer C.free(cb)
	return kcErr(C.pd_create(s, a, cb, C.UInt32(len(b))))
}

func (k *keychain) Save(b []byte) error {
	s, a := k.cstr()
	defer C.free(unsafe.Pointer(s))
	defer C.free(unsafe.Pointer(a))
	cb := C.CBytes(b)
	defer C.free(cb)
	return kcErr(C.pd_save(s, a, cb, C.UInt32(len(b))))
}

func (k *keychain) Delete() error {
	s, a := k.cstr()
	defer C.free(unsafe.Pointer(s))
	defer C.free(unsafe.Pointer(a))
	return kcErr(C.pd_delete(s, a))
}

// Adopt reads the item with a prompt (the owner types his password and
// chooses Allow), then deletes it and creates it again trusting this build
// alone. The bytes are written back at once; a failure between the two
// steps loses the item (the lead provisions again).
func (k *keychain) Adopt() ([]byte, error) {
	s, a := k.cstr()
	defer C.free(unsafe.Pointer(s))
	defer C.free(unsafe.Pointer(a))
	var n C.UInt32
	var p unsafe.Pointer
	if err := kcErr(C.pd_read_prompting(s, a, &n, &p)); err != nil {
		return nil, err
	}
	b := C.GoBytes(p, C.int(n))
	C.pd_free(p)
	if err := kcErr(C.pd_delete(s, a)); err != nil {
		return nil, err
	}
	if err := k.Create(b); err != nil {
		return nil, fmt.Errorf("the item was removed but not written again: %w", err)
	}
	return b, nil
}
