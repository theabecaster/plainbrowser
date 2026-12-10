package main

// The help place catalog (Packages/PlainKit/Sources/BrowserCore/HelpPlace.swift,
// docs/research/team-friend-design.md §6.2): the ids an operator's reply may
// name with --place. A test keeps this list equal to the app's. Ids a later
// build adds come from the shipped help bundles (PLAIN_TEAM_HELP_DIR, each
// help-<build>.json's "places").

import (
	"encoding/json"
	"os"
	"path/filepath"

	"plainbrowser.com/plain-friends/assist"
)

var catalogPlaces = []string{"settings.searchEngine", "settings.tabLayout", "settings.archiveTabs", "settings.appearance", "settings.pageAppearance", "settings.appIcon", "settings.import", "settings.autofill", "settings.privacyReport", "settings.clearHistory", "settings.about", "page.menu", "page.reader", "page.translate", "page.summarize", "page.find", "page.share", "page.favorite", "page.readLater", "page.send", "page.comments", "page.listen", "page.siteSettings", "page.contentBlocking", "page.cookieBanners", "page.zoom", "page.popups", "page.desktopSite", "page.permissions", "page.appearance", "tabs.switcher", "tabs.private", "tabs.archived", "tabs.menu", "history", "readingList", "favorites", "downloads", "messages", "messages.new", "messages.addFriends", "passport", "passport.readReceipts", "passport.notifications", "passport.signOut", "passport.deleteAccount"}

// knownPlace reports whether id is a place some build has.
func (t *Team) knownPlace(id string) bool {
	if !validPlace(id) {
		return false
	}
	for _, p := range catalogPlaces {
		if p == id {
			return true
		}
	}
	if t.cfg.HelpDir == "" {
		return false
	}
	files, _ := filepath.Glob(filepath.Join(t.cfg.HelpDir, "help-*.json"))
	for _, name := range files {
		if filepath.Base(name) == assist.DevHelpFile {
			continue // the dev bundle holds articles no shipped build has yet
		}
		b, err := os.ReadFile(name)
		if err != nil {
			continue
		}
		var h struct {
			Places []string `json:"places"`
		}
		if json.Unmarshal(b, &h) != nil {
			continue
		}
		for _, p := range h.Places {
			if p == id {
				return true
			}
		}
	}
	return false
}
