package main

// Review mode (docs/app-review-guide.md, "The review accounts"; decisions
// "App Review: the review accounts"): one friend, Plain Team (@plain.team),
// on the production server, for App Review.
//
//	plain-friends -review
//
// It signs in with the team's review code (no email: auth/review.go), then
// behaves as a quiet, polite friend to exactly one account, @plain.review:
//   - once that account has published its keys (the reviewer signed in on
//     a phone), it opens their DM and says hello, so the reviewer sees a
//     real end-to-end encrypted conversation at once;
//   - it answers @plain.review's messages with a read receipt, typing and a
//     short reply, sometimes a reaction; no cards, edits, unsends or groups;
//   - it never accepts a request, and ignores everyone else;
//   - once, it seeds a few comments on plainbrowser.com's Site Comments.
// `plain-server review setup` made both accounts and their friendship; a
// reset gives @plain.review a new account, which the bot notices by itself.
//
// Credentials: PLAIN_REVIEW_TEAM_EMAIL and PLAIN_REVIEW_TEAM_CODE, else the
// login Keychain item "plain-review-team" (account: the address, password:
// the code). Read only to sign in, never written or logged.

import (
	"bytes"
	"context"
	"encoding/hex"
	"errors"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

// Review is the review mode's settings.
type Review struct {
	Handle       string // the reviewer's handle
	CommentsHost string // where the comments are seeded; "" for none
}

const (
	reviewTeamName   = "team"
	reviewHandle     = "plain.review"
	reviewKeychain   = "plain-review-team"
	reviewLookupGap  = 2 * time.Minute // handle lookups are 60 an hour per account
	reviewDevicesGap = 15 * time.Second
)

var keychainAccount = regexp.MustCompile(`"acct"<blob>="([^"]*)"`)

// reviewCredentials reads the team's review address and code.
func reviewCredentials() (email, code string, err error) {
	email, code = os.Getenv("PLAIN_REVIEW_TEAM_EMAIL"), os.Getenv("PLAIN_REVIEW_TEAM_CODE")
	if email != "" && code != "" {
		return email, code, nil
	}
	meta, err1 := exec.Command("/usr/bin/security", "find-generic-password", "-s", reviewKeychain).Output()
	pw, err2 := exec.Command("/usr/bin/security", "find-generic-password", "-s", reviewKeychain, "-w").Output()
	m := keychainAccount.FindSubmatch(meta)
	if err1 != nil || err2 != nil || m == nil {
		return "", "", errors.New("no review credentials: set PLAIN_REVIEW_TEAM_EMAIL and PLAIN_REVIEW_TEAM_CODE, or the Keychain item " + reviewKeychain)
	}
	return string(m[1]), strings.TrimSpace(string(pw)), nil
}

// reviewSignIn is signIn for review mode: the email flow with the fixed code.
func (f *Friend) reviewSignIn(ctx context.Context) (*api.SignedIn, error) {
	email, code, err := reviewCredentials()
	if err != nil {
		return nil, err
	}
	if err := f.c.EmailStart(ctx, email); err != nil {
		return nil, err
	}
	return f.c.EmailFinish(ctx, email, code)
}

// reviewer is the review account's id, looked up at most every
// reviewLookupGap; zero while there is none.
func (f *Friend) reviewer(ctx context.Context) proto.ID {
	if time.Since(f.reviewLooked) < reviewLookupGap {
		return f.reviewID
	}
	f.reviewLooked = time.Now()
	id, err := f.c.LookupHandle(ctx, f.cfg.Review.Handle)
	switch {
	case err == nil:
		if id != f.reviewID {
			f.logf("@%s is account %s", f.cfg.Review.Handle, id)
		}
		f.reviewID = id
	case api.Code(err) == "not_found":
		f.reviewID = proto.ID{}
	default:
		f.logf("lookup @%s: %v", f.cfg.Review.Handle, err)
	}
	return f.reviewID
}

// isReviewer reports whether a is the review account.
func (f *Friend) isReviewer(ctx context.Context, a proto.ID) bool {
	if a == f.reviewID && !a.IsZero() {
		return true
	}
	// Someone else wrote: the review account may be new (a reset). Look
	// again, but not more than every 10 seconds (60 lookups an hour).
	if time.Since(f.reviewLooked) > 10*time.Second {
		f.reviewLooked = time.Time{}
	}
	return f.reviewer(ctx) == a && !a.IsZero()
}

// reviewTick says hello to a review account that has keys and has not
// been greeted under them, and seeds the comments once. The greeting is
// per account key (docs/research/new-device-keys.md §3.6): a reviewer who
// signs in on another phone and starts fresh gets a new key, an empty
// chat, and so the hello again.
func (f *Friend) reviewTick(ctx context.Context) {
	if !f.st.CommentsSeeded && f.cfg.Review.CommentsHost != "" && time.Since(f.seedTried) > time.Hour {
		f.seedTried = time.Now()
		if err := f.seedComments(ctx); err != nil {
			f.logf("comments: %v", err)
		}
	}
	if time.Since(f.devicesLooked) < reviewDevicesGap {
		return
	}
	f.devicesLooked = time.Now()
	id := f.reviewer(ctx)
	if id.IsZero() {
		return
	}
	devs, err := f.c.Devices(ctx, id)
	if err != nil || devs.List == nil {
		return // no keys yet: the reviewer has not signed in on a phone
	}
	list, err := devs.List.Open()
	if err != nil || list.AccountID != id {
		return
	}
	mark := welcomeMark(id, list.AccountKey)
	if f.st.Welcomed[mark] || f.greeting == mark {
		return
	}
	// A state from before the greeting was per key: greeted under the key
	// pinned then.
	if pin := f.st.Pins[id]; f.st.Welcomed[id.String()] && pin != nil && bytes.Equal(pin.AccountKey, list.AccountKey) {
		f.st.Welcomed[mark] = true
		f.st.save()
		return
	}
	f.greeting = mark
	if err := f.welcome(ctx, id, mark); err != nil {
		f.greeting = ""
		f.logf("hello to @%s: %v", f.cfg.Review.Handle, err)
	}
}

// helloJob names the hello's jobs (a fatal stop does not send them).
const helloJob = "hello"

// welcomeMark names one greeting: the account under one account key.
func welcomeMark(id proto.ID, accountKey []byte) string {
	return id.String() + "/" + hex.EncodeToString(accountKey)
}

// reviewHello is the first message, said in two lines.
var reviewHello = []string{
	"Hi! This is Plain Team, a test account that answers automatically 👋",
	"This chat is end-to-end encrypted: only your phone and ours can read it. Send a message, a photo or a link to try it.",
}

// welcome opens the DM with the reviewer (or uses the one they opened)
// and says hello. The greeting is recorded once its last line was sent; a
// line that fails is said again from the start at a later tick.
func (f *Friend) welcome(ctx context.Context, id proto.ID, mark string) error {
	dm := proto.DMConversationID(f.st.AccountID, id)
	if f.conv(dm).Head() == nil {
		if _, err := f.createDM(ctx, id); err != nil {
			// Not made (or made by them first, which the queue will bring):
			// forget the local copy and try again on the next tick.
			delete(f.st.Convs, dm)
			return err
		}
		f.logf("opened the DM %s", dm)
	}
	for i, line := range reviewHello {
		line, last := line, i == len(reviewHello)-1
		f.later(time.Duration(1+2*i)*time.Second, helloJob, func(ctx context.Context) error {
			if f.greeting != mark {
				return nil // an earlier line failed: the hello starts over
			}
			if err := f.say(ctx, dm, line, nil); err != nil {
				f.greeting = ""
				return err
			}
			if last {
				f.st.Welcomed[mark] = true
				f.greeting = ""
			}
			return nil
		})
	}
	return nil
}

// reviewComments are seeded once on CommentsHost, the last as a reply to
// the first. No links: an account under 7 days old may not post them.
var reviewComments = []string{
	"Welcome! Every website has one public comment thread in Plain. This one is plainbrowser.com's.",
	"Touch and hold a comment to like it, reply, report it or block its author.",
}

const reviewCommentReply = "Comments are public. Messages are private and end-to-end encrypted."

func (f *Friend) seedComments(ctx context.Context) error {
	host := f.cfg.Review.CommentsHost
	mode, comments, err := f.c.ReadComments(ctx, host)
	if err != nil {
		return err
	}
	if mode != "open" && mode != "slow" {
		return errors.New("comments on " + host + " are " + mode)
	}
	for _, c := range comments {
		if c.Author != nil && c.Author.Handle == f.handle {
			f.st.CommentsSeeded = true // seeded before (a lost state)
			return f.st.save()
		}
	}
	var first string
	for i, body := range reviewComments {
		id, err := f.c.PostComment(ctx, host, "", body)
		if err != nil {
			return err
		}
		if i == 0 {
			first = id
		}
	}
	if _, err := f.c.PostComment(ctx, host, first, reviewCommentReply); err != nil {
		return err
	}
	f.st.CommentsSeeded = true
	f.logf("seeded %d comments on %s", len(reviewComments)+1, host)
	return f.st.save()
}
