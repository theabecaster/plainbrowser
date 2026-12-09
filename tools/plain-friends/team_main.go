//go:build plainteam

package main

// plain-team: Plain Team's own binary (team.go). Built with
//
//	go build -tags plainteam,assist -o plain-team .
//
// (without `assist` while that package is not in the tree).

import "os"

func main() { os.Exit(teamMain(os.Args[1:], os.Stdout, os.Stderr, os.Getenv)) }
