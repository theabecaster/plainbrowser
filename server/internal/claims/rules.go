// Package claims is site claims (docs/research/site-claim-design.md): a
// site's owner proves a host by one DNS record and can then manage that
// host's Site Comments thread. This file is step 1, the pure rules: which
// hosts can be claimed, the record's name and value, and how one
// resolver's answer is read. Nothing here touches the network or the
// database.
package claims

import (
	"crypto/rand"
	"encoding/base32"
	"strings"

	"golang.org/x/net/dns/dnsmessage"
	"golang.org/x/net/publicsuffix"
)

// The fixed numbers of §2.1 and §2.3.
const (
	// MaxHostBytes: "_plain." (7 bytes) before the host must still fit the
	// 253 bytes of a DNS name.
	MaxHostBytes = 246
	// RecordLabel is the record's first label (§2.3).
	RecordLabel = "_plain"
	// ValuePrefix starts every record value.
	ValuePrefix = "plain-site="
	// tokenBytes is 160 bits from the system's generator.
	tokenBytes = 20
	// tokenChars is tokenBytes in base32 without padding.
	tokenChars = 32
	// maxRecords and maxTXTBytes bound what is read of one answer.
	maxRecords  = 16
	maxTXTBytes = 4096
)

// tokenEncoding is RFC 4648 base32 in lowercase: letters and digits only,
// so it survives panels that lowercase (§1.4).
var tokenEncoding = base32.NewEncoding("abcdefghijklmnopqrstuvwxyz234567").WithPadding(base32.NoPadding)

// NewValue returns a fresh record value, plain-site=<32 characters>.
func NewValue() string {
	b := make([]byte, tokenBytes)
	if _, err := rand.Read(b); err != nil {
		panic("claims: no randomness: " + err.Error()) // crypto/rand never fails on supported systems
	}
	return ValuePrefix + tokenEncoding.EncodeToString(b)
}

// ValidValue reports whether v is a value NewValue could have made.
func ValidValue(v string) bool {
	tok, ok := strings.CutPrefix(v, ValuePrefix)
	if !ok || len(tok) != tokenChars {
		return false
	}
	for i := 0; i < len(tok); i++ {
		c := tok[i]
		if !(c >= 'a' && c <= 'z' || c >= '2' && c <= '7') {
			return false
		}
	}
	return true
}

// RecordName is the full name the record lives at.
func RecordName(host string) string { return RecordLabel + "." + host }

// Refusal says why a host cannot be claimed in the app ("This site can't
// be claimed."). The empty Refusal means it can, as far as the pure rules
// go; the denied list is the database's (Store.Denied).
type Refusal string

// The refusals of §2.1.
const (
	Claimable         Refusal = ""
	NotAKey           Refusal = "not_a_key"
	TooLong           Refusal = "too_long"
	PublicSuffix      Refusal = "public_suffix"
	UnderPrivateSufix Refusal = "under_private_suffix"
)

// Check applies §2.1's pure rules to a thread key. validKey is Site
// Comments' own key test (comments.ValidKey), passed in so this package
// does not import comments (comments asks claims, never the reverse).
func Check(host string, validKey func(string) bool) Refusal {
	if !validKey(host) {
		return NotAKey
	}
	if len(host) > MaxHostBytes {
		return TooLong
	}
	suffix, icann := publicsuffix.PublicSuffix(host)
	if suffix == host {
		return PublicSuffix
	}
	if !icann && strings.Count(suffix, ".") >= 1 {
		// A PRIVATE-section suffix (github.io, myshopify.com): a host
		// directly under it is one customer's site, whose owner cannot
		// write DNS there. A deeper host is refused too: it is still
		// inside the hosting company's zone.
		return UnderPrivateSufix
	}
	return Claimable
}

// RegistrableDomain is the host's public suffix plus one label, or the
// host itself when the list cannot say. It groups hosts in the limits and
// is the zone the record's short name is relative to (§4.2, simplified in
// round 3: no SOA lookup).
func RegistrableDomain(host string) string {
	d, err := publicsuffix.EffectiveTLDPlusOne(host)
	if err != nil {
		return host
	}
	return d
}

// ShortName is the record's name as a DNS panel for the registrable
// domain wants it: "_plain" for nytimes.com, "_plain.blog" for
// blog.example.com.
func ShortName(host string) string {
	zone := RegistrableDomain(host)
	if host == zone {
		return RecordLabel
	}
	return RecordLabel + "." + strings.TrimSuffix(host, "."+zone)
}

// Kind is how one resolver's answer is sorted (§2.5).
type Kind int

// The kinds of one answer. Found and Absent are per value (Result.For);
// an answer is Alias or Broken for every value at once.
const (
	Broken Kind = iota
	Found
	Absent
	Alias
)

func (k Kind) String() string {
	switch k {
	case Found:
		return "found"
	case Absent:
		return "absent"
	case Alias:
		return "alias"
	}
	return "broken"
}

// Result is one resolver's answer for TXT at a record name.
type Result struct {
	// Kind is Broken, Alias, or Absent for an answer that holds TXT
	// records (or none): Found is never stored here, see For.
	Kind Kind
	// Values are the TXT records at the exact name, each joined and
	// trimmed (§2.3 step 3).
	Values []string
	// AD is the resolver's "validated by DNSSEC" bit.
	AD bool
}

// For sorts the answer for one claim's value.
func (r Result) For(value string) Kind {
	if r.Kind != Absent {
		return r.Kind
	}
	for _, v := range r.Values {
		if v == value {
			return Found
		}
	}
	return Absent
}

// typeDNAME is RFC 6672's record type; dnsmessage has no name for it.
const typeDNAME = dnsmessage.Type(39)

// Query is the wire question for TXT at name: ID 0 (RFC 8484 §4.1), RD
// set, CD clear so the resolver validates.
func Query(name string) ([]byte, error) {
	n, err := dnsmessage.NewName(strings.TrimSuffix(name, ".") + ".")
	if err != nil {
		return nil, err
	}
	b := dnsmessage.NewBuilder(nil, dnsmessage.Header{RecursionDesired: true})
	if err := b.StartQuestions(); err != nil {
		return nil, err
	}
	if err := b.Question(dnsmessage.Question{Name: n, Type: dnsmessage.TypeTXT, Class: dnsmessage.ClassINET}); err != nil {
		return nil, err
	}
	return b.Finish()
}

// Classify reads one resolver's wire answer for TXT at name (§2.3, §2.5).
// It never returns Found: the answer is per value (Result.For).
func Classify(msg []byte, name string) Result {
	var p dnsmessage.Parser
	h, err := p.Start(msg)
	if err != nil || !h.Response || h.Truncated || h.OpCode != 0 {
		return Result{Kind: Broken}
	}
	want := strings.TrimSuffix(name, ".") + "."
	qs, err := p.AllQuestions()
	if err != nil || len(qs) != 1 || qs[0].Type != dnsmessage.TypeTXT || qs[0].Class != dnsmessage.ClassINET || !strings.EqualFold(qs[0].Name.String(), want) {
		return Result{Kind: Broken}
	}
	switch h.RCode {
	case dnsmessage.RCodeSuccess, dnsmessage.RCodeNameError:
		// NXDOMAIN may hold a CNAME that leads nowhere: an alias.
	default:
		return Result{Kind: Broken}
	}
	var values []string
	records, total := 0, 0
	alias := false
	for {
		rh, err := p.AnswerHeader()
		if err == dnsmessage.ErrSectionDone {
			break
		}
		if err != nil {
			return Result{Kind: Broken}
		}
		records++
		if records > maxRecords {
			return Result{Kind: Broken}
		}
		switch rh.Type {
		case dnsmessage.TypeCNAME, typeDNAME:
			alias = true
			if err := p.SkipAnswer(); err != nil {
				return Result{Kind: Broken}
			}
		case dnsmessage.TypeTXT:
			txt, err := p.TXTResource()
			if err != nil {
				return Result{Kind: Broken}
			}
			joined := strings.Join(txt.TXT, "")
			total += len(joined) // every TXT in the answer counts (§9.1 L16)
			if total > maxTXTBytes {
				return Result{Kind: Broken}
			}
			if rh.Class != dnsmessage.ClassINET || !strings.EqualFold(rh.Name.String(), want) || h.RCode != dnsmessage.RCodeSuccess {
				continue
			}
			values = append(values, normalize(joined))
		default:
			if err := p.SkipAnswer(); err != nil {
				return Result{Kind: Broken}
			}
		}
	}
	if alias {
		return Result{Kind: Alias, AD: h.AuthenticData}
	}
	return Result{Kind: Absent, Values: values, AD: h.AuthenticData}
}

// normalize trims spaces and one pair of surrounding quotes (§2.3 step 3),
// for panels that store the quotes as part of the value.
func normalize(v string) string {
	v = strings.TrimSpace(v)
	if len(v) >= 2 && v[0] == '"' && v[len(v)-1] == '"' {
		v = strings.TrimSpace(v[1 : len(v)-1])
	}
	return v
}

// Verdict is what one check decides for one value (§2.5).
type Verdict int

// The verdicts.
const (
	Unknown Verdict = iota
	There
	Gone
)

func (v Verdict) String() string {
	switch v {
	case There:
		return "there"
	case Gone:
		return "gone"
	}
	return "unknown"
}

// Decide is the plain majority of §2.5: at least two of the three
// resolvers found the value, or at least two say absent or alias.
// Anything else is Unknown. One resolver alone never decides.
func Decide(kinds []Kind) Verdict {
	found, gone := 0, 0
	for _, k := range kinds {
		switch k {
		case Found:
			found++
		case Absent, Alias:
			gone++
		}
	}
	switch {
	case found >= 2:
		return There
	case gone >= 2:
		return Gone
	}
	return Unknown
}
