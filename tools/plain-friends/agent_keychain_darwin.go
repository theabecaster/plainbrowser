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
// Every call names the login keychain itself. The SecKeychain calls are
// deprecated; they still hold on macOS 27.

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

// pd_check_partitions parses the partition entry's description, a property
// list (hex-encoded, as the Keychain stores it, or plain), and requires
// {"Partitions": [want]}: exactly one partition, this binary's cdhash.
static OSStatus pd_check_partitions(CFStringRef desc, const char *want) {
	if (!desc) return PD_PARTITION;
	char d[8192] = {0};
	if (!CFStringGetCString(desc, d, sizeof d, kCFStringEncodingUTF8)) return PD_PARTITION;
	size_t n = strlen(d);
	int hex = n > 0 && n % 2 == 0;
	for (size_t k = 0; k < n && hex; k++) hex = isxdigit((unsigned char)d[k]);
	UInt8 raw[4096];
	CFIndex rn = 0;
	if (hex) {
		if (n / 2 > sizeof raw) return PD_PARTITION;
		for (size_t k = 0; k + 1 < n; k += 2) {
			unsigned int c;
			if (sscanf(d + k, "%2x", &c) != 1) return PD_PARTITION;
			raw[rn++] = (UInt8)c;
		}
	} else {
		if (n > sizeof raw) return PD_PARTITION;
		memcpy(raw, d, n);
		rn = (CFIndex)n;
	}
	CFDataRef data = CFDataCreate(NULL, raw, rn);
	if (!data) return PD_PARTITION;
	CFPropertyListRef pl = CFPropertyListCreateWithData(NULL, data, kCFPropertyListImmutable, NULL, NULL);
	CFRelease(data);
	if (!pl) return PD_PARTITION;
	OSStatus res = PD_PARTITION;
	if (CFGetTypeID(pl) == CFDictionaryGetTypeID()) {
		CFTypeRef parts = CFDictionaryGetValue((CFDictionaryRef)pl, CFSTR("Partitions"));
		if (parts && CFGetTypeID(parts) == CFArrayGetTypeID() && CFArrayGetCount((CFArrayRef)parts) == 1) {
			CFTypeRef one = CFArrayGetValueAtIndex((CFArrayRef)parts, 0);
			char got[128] = {0};
			if (one && CFGetTypeID(one) == CFStringGetTypeID() &&
				CFStringGetCString((CFStringRef)one, got, sizeof got, kCFStringEncodingUTF8)) {
				pd_lower(got);
				if (strcmp(got, want) == 0) res = 0;
			}
		}
	}
	CFRelease(pl);
	return res;
}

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
			res = pd_check_partitions(desc, want);
		}
		if (apps) CFRelease(apps);
		if (desc) CFRelease(desc);
		if (auths) CFRelease(auths);
	}
	CFRelease(acls);
	if (!res && (!sawDecrypt || !sawPartition)) res = PD_ACL_OTHER;
	return res;
}

// pd_kcpath is the login keychain's file, set by Go from the passwd
// database (never $HOME, which a caller controls): every item lives there,
// never in the search list's first keychain or the default one.
static char pd_kcpath[1024];
static void pd_set_kc(const char *p) { strncpy(pd_kcpath, p, sizeof pd_kcpath - 1); }
static OSStatus pd_login(SecKeychainRef *kc) {
	if (!pd_kcpath[0]) return errSecNoSuchKeychain;
	return SecKeychainOpen(pd_kcpath, kc);
}

static OSStatus pd_find(const char *svc, const char *acct, SecKeychainItemRef *it, UInt32 *len, void **data) {
	SecKeychainRef kc = NULL;
	OSStatus st = pd_login(&kc);
	if (st) return st;
	st = SecKeychainFindGenericPassword(kc, (UInt32)strlen(svc), svc, (UInt32)strlen(acct), acct, len, data, it);
	CFRelease(kc);
	return st;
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
	SecKeychainRef kc = NULL;
	st = pd_login(&kc);
	if (!st) {
		st = SecKeychainItemCreateFromContent(kSecGenericPasswordItemClass, &al, len, data, kc, access, NULL);
		CFRelease(kc);
	}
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
	"errors"
	"fmt"
	"os"
	"os/user"
	"path/filepath"
	"strconv"
	"unsafe"
)

const agentKeychainAccount = "plain-dev"

func keychainStore(env string) secretStore {
	return &keychain{service: "com.plainbrowser.plain-dev." + env, account: agentKeychainAccount}
}

// loginKeychain is the user's login keychain file, from the passwd
// database: $HOME is the caller's to set, and would let it point the CLI
// at a keychain whose password it knows.
func init() {
	u, err := user.LookupId(strconv.Itoa(os.Getuid()))
	if err != nil || u.HomeDir == "" {
		return // pd_login then fails: errSecNoSuchKeychain
	}
	p := C.CString(filepath.Join(u.HomeDir, "Library", "Keychains", "login.keychain-db"))
	C.pd_set_kc(p)
	C.free(unsafe.Pointer(p))
}

type keychain struct{ service, account string }

func kcErr(st C.OSStatus) error {
	switch st {
	case 0:
		return nil
	case C.errSecItemNotFound:
		return errNoItem
	case C.errSecNoSuchKeychain:
		return fmt.Errorf("no login keychain for this user")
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
	return C.CString(k.service), C.CString(k.account)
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

// deleteOnly deletes this item alone.
func (k *keychain) deleteOnly() error {
	s, a := k.cstr()
	defer C.free(unsafe.Pointer(s))
	defer C.free(unsafe.Pointer(a))
	return kcErr(C.pd_delete(s, a))
}

// Delete deletes the item, and a staging copy an interrupted adopt left.
func (k *keychain) Delete() error {
	s, a := k.cstr()
	defer C.free(unsafe.Pointer(s))
	defer C.free(unsafe.Pointer(a))
	if k.account == agentKeychainAccount {
		if err := k.staging().Delete(); err != nil && !errors.Is(err, errNoItem) {
			return err
		}
	}
	return kcErr(C.pd_delete(s, a))
}

// staging is the item that holds the bytes while adopt moves them, so no
// step loses them: a half-done adopt finishes on the next run.
func (k *keychain) staging() *keychain {
	return &keychain{service: k.service, account: agentKeychainAccount + ".adopting"}
}

// Adopt reads the item with a prompt (the owner types his password and
// chooses Allow), copies it to a staging item this build owns, deletes the
// old one, writes it again trusting this build alone, and drops the copy.
func (k *keychain) Adopt() ([]byte, error) {
	st := k.staging()
	if b, err := st.Load(); err == nil {
		// An earlier adopt stopped after the copy. Only when the item is
		// gone is the copy the one left: finish the move. Readable by this
		// build: the move finished, the copy is stale. There but not ours:
		// the old build may have written since, so the copy goes and the
		// adopt starts over from the item.
		_, lerr := k.Load()
		if errors.Is(lerr, errNoItem) {
			if err := k.Create(b); err != nil {
				return nil, err
			}
			return b, st.Delete()
		}
		if err := st.Delete(); err != nil {
			return nil, err
		}
		if lerr == nil {
			return k.Load()
		}
	}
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
	if err := st.Create(b); err != nil {
		return nil, fmt.Errorf("staging copy: %w", err)
	}
	if err := kcErr(C.pd_delete(s, a)); err != nil {
		return nil, err
	}
	if err := k.Create(b); err != nil {
		return nil, fmt.Errorf("the staging copy holds the item; run adopt again: %w", err)
	}
	return b, st.Delete()
}
