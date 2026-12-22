//go:build !(plaindev && darwin && cgo)

package main

import "errors"

// keychainStore exists only in the macOS plain-dev build.
func keychainStore(env string) secretStore { return noKeychain{} }

type noKeychain struct{}

var errNoKeychain = errors.New("plain-dev keeps its keys in the macOS login Keychain: this build has none")

func (noKeychain) Load() ([]byte, error)  { return nil, errNoKeychain }
func (noKeychain) Create([]byte) error    { return errNoKeychain }
func (noKeychain) Save([]byte) error      { return errNoKeychain }
func (noKeychain) Delete() error          { return errNoKeychain }
func (noKeychain) Adopt() ([]byte, error) { return nil, errNoKeychain }
