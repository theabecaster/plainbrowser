// Package bucket is the object store behind an interface: the deletion
// list (operations 6) and, later, attachments. Tests use the in-memory
// fake; nothing in tests talks to a real bucket.
package bucket

import (
	"context"
	"errors"
	"sort"
	"strings"
	"sync"
	"time"
)

// ErrNotFound is returned for a missing object.
var ErrNotFound = errors.New("bucket: object not found")

// Object is one listed object.
type Object struct {
	Key          string
	Size         int64
	LastModified time.Time
}

// Store is what the server needs from the bucket. A call counts only when
// it returns nil (a 2xx answer); every call is idempotent.
type Store interface {
	Put(ctx context.Context, key string, body []byte) error
	Get(ctx context.Context, key string) ([]byte, error)
	Delete(ctx context.Context, key string) error
	// List returns every object under prefix, with LastModified.
	List(ctx context.Context, prefix string) ([]Object, error)
}

// Memory is an in-memory Store for tests and local runs.
type Memory struct {
	mu      sync.Mutex
	objects map[string]memObject
	now     func() time.Time
	// Fail, when set, is consulted before every call: a non-nil error is
	// returned and nothing changes. FailAfter makes the change and then
	// reports an error (a write that landed without an answer).
	Fail      func(op, key string) error
	FailAfter func(op, key string) error
	// Calls records every call as "op key", in order.
	Calls []string
}

type memObject struct {
	body []byte
	at   time.Time
}

// NewMemory returns an empty store whose LastModified comes from now.
func NewMemory(now func() time.Time) *Memory {
	if now == nil {
		now = time.Now
	}
	return &Memory{objects: map[string]memObject{}, now: now}
}

func (m *Memory) begin(op, key string) error {
	m.Calls = append(m.Calls, op+" "+key)
	if m.Fail != nil {
		return m.Fail(op, key)
	}
	return nil
}

func (m *Memory) end(op, key string) error {
	if m.FailAfter != nil {
		return m.FailAfter(op, key)
	}
	return nil
}

// Put stores body under key.
func (m *Memory) Put(ctx context.Context, key string, body []byte) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if err := m.begin("put", key); err != nil {
		return err
	}
	m.objects[key] = memObject{body: append([]byte(nil), body...), at: m.now()}
	return m.end("put", key)
}

// Get returns the object's body.
func (m *Memory) Get(ctx context.Context, key string) ([]byte, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if err := m.begin("get", key); err != nil {
		return nil, err
	}
	o, ok := m.objects[key]
	if !ok {
		return nil, ErrNotFound
	}
	return append([]byte(nil), o.body...), nil
}

// Delete removes key. A missing key is not an error.
func (m *Memory) Delete(ctx context.Context, key string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if err := m.begin("delete", key); err != nil {
		return err
	}
	delete(m.objects, key)
	return m.end("delete", key)
}

// List returns the objects under prefix, sorted by key.
func (m *Memory) List(ctx context.Context, prefix string) ([]Object, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if err := m.begin("list", prefix); err != nil {
		return nil, err
	}
	var out []Object
	for k, o := range m.objects {
		if strings.HasPrefix(k, prefix) {
			out = append(out, Object{Key: k, Size: int64(len(o.body)), LastModified: o.at})
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Key < out[j].Key })
	return out, nil
}

// Has reports whether key exists (tests).
func (m *Memory) Has(key string) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	_, ok := m.objects[key]
	return ok
}

// CallLog returns a copy of the recorded calls (tests).
func (m *Memory) CallLog() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]string(nil), m.Calls...)
}
