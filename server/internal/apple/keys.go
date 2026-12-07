package apple

import (
	"context"
	"crypto/rsa"
	"encoding/json"
	"errors"
	"math/big"
	"sync"
	"sync/atomic"
	"time"
)

// Key set rules of auth §4.4.
const (
	KeysMaxBody     = 64 << 10
	keysRefreshAge  = 24 * time.Hour
	keysMaxStale    = 72 * time.Hour
	keysRefetchGap  = 60 * time.Second
	keysFetchTimout = 5 * time.Second
)

// KeyFetcher fetches the raw JWK set (GET https://appleid.apple.com/auth/keys).
// Tests use a fake; the real one is HTTPClient.
type KeyFetcher interface {
	FetchKeys(ctx context.Context) ([]byte, error)
}

type keySet struct {
	keys      map[string]*rsa.PublicKey
	fetchedAt time.Time
}

// ParseKeySet reads a JWK set and keeps only acceptable keys: kty RSA, alg
// RS256 or absent, use sig or absent, a modulus of 2048 to 4096 bits,
// exponent 65537. Others are dropped.
func ParseKeySet(body []byte) (map[string]*rsa.PublicKey, error) {
	if len(body) > KeysMaxBody {
		return nil, errors.New("apple: key set over 64 KB")
	}
	var doc struct {
		Keys []struct {
			Kty string `json:"kty"`
			Kid string `json:"kid"`
			Alg string `json:"alg"`
			Use string `json:"use"`
			N   string `json:"n"`
			E   string `json:"e"`
		} `json:"keys"`
	}
	if err := json.Unmarshal(body, &doc); err != nil {
		return nil, errors.New("apple: key set is not JSON")
	}
	out := map[string]*rsa.PublicKey{}
	for _, k := range doc.Keys {
		if k.Kty != "RSA" || k.Kid == "" || (k.Alg != "" && k.Alg != "RS256") || (k.Use != "" && k.Use != "sig") {
			continue
		}
		nb, err1 := b64.DecodeString(k.N)
		eb, err2 := b64.DecodeString(k.E)
		if err1 != nil || err2 != nil || len(eb) == 0 || len(eb) > 4 {
			continue
		}
		n := new(big.Int).SetBytes(nb)
		e := new(big.Int).SetBytes(eb)
		if n.BitLen() < 2048 || n.BitLen() > 4096 || e.Int64() != 65537 {
			continue
		}
		if _, dup := out[k.Kid]; dup {
			continue
		}
		out[k.Kid] = &rsa.PublicKey{N: n, E: 65537}
	}
	return out, nil
}

// KeyCache is Apple's key set in memory (auth §4.4). The set is one value
// behind an atomic pointer; readers never lock.
type KeyCache struct {
	fetcher KeyFetcher
	now     func() time.Time
	set     atomic.Pointer[keySet]

	mu          sync.Mutex
	inflight    chan struct{} // closed when the running fetch ends
	lastAttempt time.Time
}

// NewKeyCache returns an empty cache.
func NewKeyCache(f KeyFetcher, now func() time.Time) *KeyCache {
	return &KeyCache{fetcher: f, now: now}
}

// Key returns the key named kid. It refreshes a set older than 24 hours,
// refetches once for an unknown kid (at most one fetch per 60 s across the
// process; concurrent callers wait on the one fetch with their own
// context), and keeps a set whose refresh failed for up to 72 hours after
// its last successful fetch. With no valid set: ErrUnavailable. An unknown
// kid after the refetch: ErrToken.
func (c *KeyCache) Key(ctx context.Context, kid string) (*rsa.PublicKey, error) {
	now := c.now()
	s := c.set.Load()
	stale := s == nil || now.Sub(s.fetchedAt) > keysRefreshAge
	if !stale {
		if k, ok := s.keys[kid]; ok {
			return k, nil
		}
	}
	// The set is missing, old, or lacks the kid: one shared fetch, unless
	// one already ran in the last 60 s.
	if err := c.refresh(ctx); err != nil {
		return nil, err
	}
	s = c.set.Load()
	if s == nil || c.now().Sub(s.fetchedAt) > keysMaxStale {
		return nil, ErrUnavailable
	}
	if k, ok := s.keys[kid]; ok {
		return k, nil
	}
	return nil, ErrToken
}

// refresh runs or joins the one fetch. It returns an error only when the
// caller's context ends while waiting.
func (c *KeyCache) refresh(ctx context.Context) error {
	c.mu.Lock()
	done := c.inflight
	if done == nil {
		if !c.lastAttempt.IsZero() && c.now().Sub(c.lastAttempt) < keysRefetchGap {
			c.mu.Unlock()
			return nil // fetched or tried within 60 s: use what is cached
		}
		done = make(chan struct{})
		c.inflight = done
		c.lastAttempt = c.now()
		go c.fetch(done)
	}
	c.mu.Unlock()
	select {
	case <-done:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (c *KeyCache) fetch(done chan struct{}) {
	defer func() {
		c.mu.Lock()
		c.inflight = nil
		c.mu.Unlock()
		close(done)
	}()
	ctx, cancel := context.WithTimeout(context.Background(), keysFetchTimout)
	defer cancel()
	body, err := c.fetcher.FetchKeys(ctx)
	if err != nil {
		return
	}
	keys, err := ParseKeySet(body)
	if err != nil || len(keys) == 0 {
		return
	}
	c.set.Store(&keySet{keys: keys, fetchedAt: c.now()})
}
