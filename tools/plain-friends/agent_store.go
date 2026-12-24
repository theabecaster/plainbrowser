package main

import (
	"errors"
	"sync"
)

// secretStore is the plain-dev item of one environment: in the login
// Keychain on the owner's Mac (agent_keychain_darwin.go), in memory in
// tests. Every method runs with macOS's Keychain prompts off, except
// Adopt, the one step that may ask the owner for his password.
type secretStore interface {
	Load() ([]byte, error)  // errNoItem when there is none
	Create(b []byte) error  // refuses when one exists
	Save(b []byte) error    // replaces the content of the existing item
	Delete() error          // errNoItem when there is none
	Adopt() ([]byte, error) // read with a prompt, then write again trusting this build only
}

var errNoItem = errors.New("no item")

// memStore is a secretStore in memory (tests).
type memStore struct {
	mu   sync.Mutex
	data []byte
}

func (m *memStore) Load() ([]byte, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.data == nil {
		return nil, errNoItem
	}
	return append([]byte(nil), m.data...), nil
}

func (m *memStore) Create(b []byte) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.data != nil {
		return errors.New("exists")
	}
	m.data = append([]byte(nil), b...)
	return nil
}

func (m *memStore) Save(b []byte) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.data == nil {
		return errNoItem
	}
	m.data = append([]byte(nil), b...)
	return nil
}

func (m *memStore) Delete() error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.data == nil {
		return errNoItem
	}
	m.data = nil
	return nil
}

func (m *memStore) Adopt() ([]byte, error) { return m.Load() }
