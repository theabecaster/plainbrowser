package app

import (
	"io"
	"net"
	"net/http"
	"strings"

	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ops"
	"plainbrowser.com/server/internal/web"
)

// routes builds the API mux. Every pattern names its method, so the log's
// route is the template and never the raw path.
func (a *App) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/", httpx.NotFound)
	// app wraps an endpoint the Plain app calls: it needs Plain-Client.
	a.Patterns = nil
	app := func(pattern string, h httpx.Handler) {
		a.Patterns = append(a.Patterns, pattern)
		mux.Handle(pattern, httpx.RequireClient(h))
	}
	au := a.Auth
	app("POST /v1/auth/apple/nonce", au.HandleAppleNonce)
	app("POST /v1/auth/apple", au.HandleApple)
	app("POST /v1/auth/signup", au.HandleSignup)
	app("POST /v1/auth/email/start", au.HandleEmailStart)
	app("POST /v1/auth/email/finish", au.HandleEmailFinish)
	app("POST /v1/auth/team", au.HandleTeamSignIn)
	app("GET /v1/team/provider", au.HandleTeamProvider)
	app("POST /v1/auth/agent", au.HandleAgentSignIn)
	app("POST /v1/auth/passkey/sign-in/begin", au.HandlePasskeySignInBegin)
	app("POST /v1/auth/passkey/sign-in/finish", au.HandlePasskeySignInFinish)
	app("POST /v1/auth/passkey/register/begin", au.HandlePasskeyRegisterBegin)
	app("POST /v1/auth/passkey/register/finish", au.HandlePasskeyRegisterFinish)
	app("GET /v1/auth/methods", au.HandleMethods)
	app("DELETE /v1/auth/methods/apple", au.HandleRemoveApple)
	app("DELETE /v1/auth/methods/passkeys/{id}", au.HandleRemovePasskey)
	app("POST /v1/auth/sign-out", au.HandleSignOut)
	app("GET /v1/account", au.HandleAccount)
	app("GET /v1/account/status", au.HandleAccountStatus)
	app("POST /v1/account/handle/check", au.HandleHandleCheck)
	app("PUT /v1/account/handle", au.HandleHandleSet)
	app("POST /v1/account/delete", au.HandleDelete)
	app("GET /v1/account/profile", au.HandleProfileGet)
	app("PUT /v1/account/profile", au.HandleProfilePut)
	// Moderation notices (docs/messages-api.md "Moderation notices"): a banned session reaches them.
	nt := a.Notes
	app("GET /v1/account/notices", nt.HandleList)
	app("POST /v1/account/notices/seen", nt.HandleSeen)
	app("GET /v1/account/notices/{id}", nt.HandleOne)
	app("POST /v1/account/notices/{id}/appeal", nt.HandleAppeal)
	app("POST /v1/invites/preview", au.HandleInvitePreview)
	// Dev sign-in: the dev environment with its secret set, never prod.
	if au.DevAuthEnabled() {
		app("POST /v1/auth/dev", au.HandleDev)
		app("POST /v1/dev/email-code", au.HandleDevEmailCode)
		app("POST /v1/dev/accounts", au.HandleDevAccounts)
	}
	// The testers command over HTTP, under the same condition (ops/testers.go).
	if ops.TestersEnabled(au) {
		app("POST /v1/dev/testers", ops.HandleTesters(&ops.Env{Pool: a.Pool, Clock: a.deps.Clock, Auth: au, Out: io.Discard}))
	}
	dv := a.Devs
	app("POST /v1/account/identity", dv.HandleIdentity)
	app("POST /v1/account/identity/replace", dv.HandleReplace)
	// Use Another Device (docs/research/key-recovery-design.md §4.5).
	app("GET /v1/account/joins/status", dv.HandleJoinStatus)
	app("GET /v1/account/joins/live", dv.HandleJoinLive)
	app("GET /v1/account/joins/mine/blob", dv.HandleJoinBlob)
	app("POST /v1/account/joins", dv.HandleJoinStart)
	app("GET /v1/account/joins/{join}", dv.HandleJoinGet)
	app("PUT /v1/account/joins/{join}", dv.HandleJoinPut)
	app("DELETE /v1/account/joins/{join}", dv.HandleJoinDelete)
	app("PUT /v1/devices/me/joins", dv.HandleJoinsCapable)
	app("POST /v1/devices", dv.HandleEnroll)
	app("PUT /v1/account/devices", dv.HandlePutDevices)
	app("GET /v1/accounts/{account_id}/devices", dv.HandleGetDevices)
	app("GET /v1/accounts/{account_id}/devices/history", dv.HandleListHistory)
	app("POST /v1/devices/me/prekeys", dv.HandlePrekeys)
	app("PUT /v1/devices/me/push", dv.HandlePutPush)
	app("DELETE /v1/devices/me/push", dv.HandleDeletePush)
	app("GET /v1/handles/{handle}", dv.HandleHandleLookup)
	app("GET /v1/queue", dv.HandleQueue)
	app("GET /v1/queue/rows/{q}", dv.HandleQueueRow)
	app("POST /v1/queue/ack", dv.HandleAck)
	app("GET /v1/conversations", dv.HandleConversations)
	app("GET /v1/conversations/{id}", dv.HandleConversation)
	app("GET /v1/conversations/{id}/commits", dv.HandleCommits)
	app("POST /v1/conversations/{id}/commits", dv.HandleCommit)
	app("POST /v1/bundles", dv.HandleBundle)
	app("GET /v1/events", dv.HandleEvents)
	app("POST /v1/conversations/{id}/typing", dv.HandleTyping)
	app("POST /v1/conversations/{id}/accept", dv.HandleAccept)
	app("DELETE /v1/conversations/{id}/request", dv.HandleDeleteRequest)
	app("PUT /v1/blocks/{account_id}", dv.HandleBlock)
	app("DELETE /v1/blocks/{account_id}", dv.HandleUnblock)
	app("GET /v1/blocks", dv.HandleBlocks)
	app("GET /v1/friends", dv.HandleFriends)
	app("POST /v1/conversations/{id}/read", dv.HandleRead)
	app("GET /v1/unread", dv.HandleUnread)
	app("PUT /v1/conversations/{id}/mute", dv.HandleMute)
	app("DELETE /v1/conversations/{id}/mute", dv.HandleUnmute)
	app("POST /v1/conversations/{id}/visible", dv.HandleVisible)
	app("POST /v1/invites", dv.HandleInviteMint)
	app("GET /v1/invites", dv.HandleInvites)
	app("DELETE /v1/invites/{id}", dv.HandleInviteDelete)
	app("POST /v1/reports", dv.HandleReport)
	app("POST /v1/attachments", dv.HandleReserve)
	app("POST /v1/attachments/{id}/finalize", dv.HandleFinalize)
	app("GET /v1/attachments/{id}", dv.HandleDownload)
	app("DELETE /v1/attachments/{id}", dv.HandleGiveUp)
	app("PUT /v1/attachments/{id}/parts", dv.HandlePart)
	app("GET /v1/attachments/{id}/parts", dv.HandleParts)
	app("GET /v1/account/settings", dv.HandleSettingsGet)
	app("PUT /v1/account/settings", dv.HandleSettingsPut)
	app("POST /v1/history/records", dv.HandleHistoryPost)
	app("GET /v1/history/records", dv.HandleHistoryGet)
	app("POST /v1/history/forget", dv.HandleHistoryForget)
	// People Nearby (wire §8A).
	nb := a.Near
	app("PUT /v1/nearby", nb.HandlePublish)
	app("DELETE /v1/nearby/{id}", nb.HandleEnd)
	app("POST /v1/nearby/resolve", nb.HandleResolve)
	app("POST /v1/nearby/around", nb.HandleAround)
	// Site Comments (site-comments §11). The four read routes take no
	// session and never look at Authorization; the host is in the body, so
	// no log or edge log of paths ever holds it.
	cm := a.Cmts
	app("POST /v1/comments/read", cm.HandleRead)
	app("POST /v1/comments/replies", cm.HandleReplies)
	app("POST /v1/comments/get", cm.HandleGet)
	app("POST /v1/comments/one", cm.HandleOne)
	app("POST /v1/comments", cm.HandlePost)
	app("DELETE /v1/comments/{id}", cm.HandleDelete)
	app("PUT /v1/comments/{id}/like", cm.HandleLike)
	app("DELETE /v1/comments/{id}/like", cm.HandleUnlike)
	app("DELETE /v1/comments/{id}/mention", cm.HandleRemoveMention)
	app("GET /v1/comments/{id}/mine", cm.HandleMine)
	app("GET /v1/comments/mentions", cm.HandleNames)
	app("GET /v1/comments/liked", cm.HandleLiked)
	// The site owner's tools (site-claim-design §5.3): the hidden list is
	// everyone's, the rest the holder's.
	app("POST /v1/comments/hidden", cm.HandleHidden)
	app("PUT /v1/comments/{id}/hide", cm.HandleHide)
	app("DELETE /v1/comments/{id}/hide", cm.HandleUnhide)
	app("PUT /v1/comments/{id}/pin", cm.HandlePin)
	app("DELETE /v1/comments/{id}/pin", cm.HandleUnpin)
	app("POST /v1/comments/{id}/report", cm.HandleReport)
	// Site claims (site-claim-design §5.3). Hosts travel in bodies, never in paths.
	sc := a.Claims
	app("POST /v1/sites/claims", sc.HandleStart)
	app("GET /v1/sites/claims", sc.HandleList)
	app("POST /v1/sites/claims/{id}/check", sc.HandleLook)
	app("DELETE /v1/sites/claims/{id}", sc.HandleRelease)
	app("PUT /v1/sites/claims/{id}/mode", sc.HandleMode)
	// AI summary reports: anonymous, no session read (docs/privacy.md).
	app("POST /v1/ai-reports", a.AIRep.Handle)
	// Apple calls this one: no Plain-Client header.
	mux.Handle("POST /v1/auth/apple/notifications", httpx.Handler(au.HandleAppleNotice))
	a.Web = web.New(web.Config{Host: a.cfg.WebHost, Target: a.cfg.GetPlainURL, Auto: a.cfg.GetPlainAuto,
		Scheme: a.cfg.AppScheme, AASAApps: a.cfg.AASAApps, SupportEmail: a.cfg.SupportEmail,
		TeamProcessor: a.cfg.Team.Processors[a.cfg.Team.Provider], TeamRetentionDays: a.cfg.Team.RetentionDays, RateKey: a.cfg.RateKey, Now: a.deps.Clock.Now, Log: a.deps.Log})
	return a.byHost(mux, a.Web)
}

// byHost routes by exact Host (share-plain §4.1): the API host serves /v1
// and no web route, the web host only the web routes, and any other Host
// gets 421 with an empty body. With routing off (local runs) /v1 goes to
// the API and everything else to the web routes.
func (a *App) byHost(api, site http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !a.cfg.HostRouting {
			if strings.HasPrefix(r.URL.Path, "/v1/") {
				api.ServeHTTP(w, r)
			} else {
				site.ServeHTTP(w, r)
			}
			return
		}
		host := strings.ToLower(r.Host)
		if h, _, err := net.SplitHostPort(host); err == nil {
			host = h
		}
		switch host {
		case a.cfg.APIHost:
			api.ServeHTTP(w, r)
		case a.cfg.WebHost:
			site.ServeHTTP(w, r)
		default:
			r.Pattern = "misdirected"
			w.WriteHeader(http.StatusMisdirectedRequest)
		}
	})
}
